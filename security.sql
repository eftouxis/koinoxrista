-- Ασφάλεια 31/12: τρέξε το ολόκληρο στο SQL Editor (μπορείς να το ξανατρέξεις άφοβα).
-- Προϋπόθεση: έχουν τρέξει ήδη supabase.sql, admin.sql, features.sql, storage.sql, backup.sql.
-- Όλα ή τίποτα: αν κάτι αποτύχει, δεν αλλάζει απολύτως τίποτα.
begin;

-- 0) Έλεγχος ότι οι συναρτήσεις θα μπορούν να δουν το δεύτερο βήμα σύνδεσης
do $$ begin
  perform 1 from auth.mfa_factors limit 1;
  if not exists (select 1 from pg_roles where rolname = current_user and (rolbypassrls or rolsuper)) then
    raise exception 'Ο ρόλος % δεν μπορεί να διαβάσει το auth.mfa_factors. Τρέξε το από το SQL Editor του Supabase.', current_user;
  end if;
end $$;

-- 1) Διαχειριστής: αν έχει ενεργό δεύτερο βήμα, ο κωδικός μόνος του δεν αρκεί
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where user_id = auth.uid() and role = 'admin')
     and (coalesce(auth.jwt()->>'aal', 'aal1') = 'aal2'
          or not exists (select 1 from auth.mfa_factors f where f.user_id = auth.uid() and f.status::text = 'verified'))
$$;

-- 2) Αρχεία: ο ένοικος ανοίγει μόνο όσα έχει δημοσιεύσει ο διαχειριστής
create or replace function public.file_is_published(p_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.public_info where
       jsonb_path_exists(data, '$.docs[*].path ? (@ == $p)', jsonb_build_object('p', p_name))
    or jsonb_path_exists(data, '$.months[*].items[*].files[*].path ? (@ == $p)', jsonb_build_object('p', p_name)))
$$;
revoke all on function public.file_is_published(text) from public, anon;
grant execute on function public.file_is_published(text) to authenticated;
drop policy if exists docs_read on storage.objects;
create policy docs_read on storage.objects for select to authenticated
  using (bucket_id = 'docs' and (public.is_admin() or (public.my_unit() is not null and public.file_is_published(name))));

-- 3) Αρχικοί κωδικοί: δεν μένουν στα δεδομένα ούτε στις παλιές εκδόσεις
create or replace function public.strip_passwords(d jsonb) returns jsonb
language sql immutable set search_path = public as $$ select (d - 'initPw') #- '{settings,defaultPw}' $$;

create or replace function public.keep_state_history() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and old.data is distinct from new.data then
    if not exists (select 1 from app_state_history where saved_at > now() - interval '10 minutes') then
      insert into app_state_history(data) values (strip_passwords(old.data));
      delete from app_state_history where hid not in (select hid from app_state_history order by hid desc limit 200);
    end if;
  end if;
  return new;
end $$;
create or replace function public.clean_state() returns trigger
language plpgsql set search_path = public as $$ begin new.data := strip_passwords(new.data); return new; end $$;
drop trigger if exists trg_clean_state on public.app_state;
create trigger trg_clean_state before insert or update on public.app_state
  for each row execute function public.clean_state();
update public.app_state_history set data = strip_passwords(data)
  where data ? 'initPw' or data #> '{settings,defaultPw}' is not null;
update public.app_state set data = strip_passwords(data)
  where data ? 'initPw' or data #> '{settings,defaultPw}' is not null;

-- 4) Ψηφοφορίες: μόνο σε ανοιχτή, μόνο υπαρκτή επιλογή, και ο ένοικος βλέπει μόνο τη δική του ψήφο
create or replace function public.poll_accepts(p_poll text, p_choice text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.public_info i, jsonb_array_elements(coalesce(i.data->'polls', '[]'::jsonb)) p
    where p->>'id' = p_poll and p->'open' = 'true'::jsonb and p->'options' ? p_choice)
$$;
revoke all on function public.poll_accepts(text, text) from public, anon;
grant execute on function public.poll_accepts(text, text) to authenticated;
drop policy if exists v_sel on public.votes;
create policy v_sel on public.votes for select using (is_admin() or unit_id = my_unit());
drop policy if exists v_ins on public.votes;
create policy v_ins on public.votes for insert with check (unit_id = my_unit() and poll_accepts(poll_id, choice));
drop policy if exists v_upd on public.votes;
create policy v_upd on public.votes for update using (unit_id = my_unit())
  with check (unit_id = my_unit() and poll_accepts(poll_id, choice));
create or replace function public.vote_stamp() returns trigger
language plpgsql set search_path = public as $$ begin new.voted_at := now(); return new; end $$;
drop trigger if exists trg_vote_stamp on public.votes;
create trigger trg_vote_stamp before insert or update on public.votes
  for each row execute function public.vote_stamp();

-- σύνολα ανά επιλογή (πλήθος και χιλιοστά), χωρίς να φαίνεται ποιο διαμέρισμα ψήφισε τι
create or replace function public.poll_results()
returns table (poll_id text, choice text, n bigint, w numeric)
language sql stable security definer set search_path = public as $$
  select v.poll_id, v.choice, count(*), sum(coalesce(nullif(i.data->'xe'->>v.unit_id, '')::numeric, 0))
  from public.votes v join public.public_info i on i.id = 1
  where public.is_admin() or public.my_unit() is not null
  group by v.poll_id, v.choice
$$;
revoke all on function public.poll_results() from public, anon;
grant execute on function public.poll_results() to authenticated;

-- 5) Αιτήματα: ο ένοικος γράφει μόνο τίτλο και κείμενο, με όρια· απάντηση και κατάσταση μόνο ο διαχειριστής
revoke insert, update on public.requests from authenticated;
grant insert (unit_id, title, text) on public.requests to authenticated;
grant update (status, reply) on public.requests to authenticated;
drop policy if exists r_ins on public.requests;
create policy r_ins on public.requests for insert
  with check (unit_id = my_unit() and status = 'open' and coalesce(reply, '') = ''
              and char_length(title) between 1 and 200 and char_length(coalesce(text, '')) <= 4000);
create or replace function public.request_limit() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from requests where unit_id = new.unit_id and created_at > now() - interval '1 day') >= 20 then
    raise exception 'Έχετε στείλει πολλά αιτήματα σήμερα. Δοκιμάστε αύριο.';
  end if;
  return new;
end $$;
drop trigger if exists trg_request_limit on public.requests;
create trigger trg_request_limit before insert on public.requests
  for each row execute function public.request_limit();

commit;
select 'Εντάξει: οι διορθώσεις ασφαλείας μπήκαν' as apotelesma;

-- ΑΝ ΧΑΘΕΙ ΤΟ ΚΙΝΗΤΟ με τους κωδικούς του δεύτερου βήματος, τρέξε μόνο αυτό (βάλε το email του διαχειριστή):
-- delete from auth.mfa_factors where user_id = (select id from auth.users where email = 'admin@polykatoikia.app');
