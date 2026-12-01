-- Rhedr: sublets database.
-- Paste this whole file into Supabase, SQL Editor, New query, then press Run.
-- Running it again is safe.
-- Messages between students live in a second file, messaging.sql. Run it after this one.

-- 1. Sublet listings ------------------------------------------------------
create table if not exists public.sublets (
  id            bigint generated always as identity primary key,
  created_at    timestamptz not null default now(),
  user_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  kind          text not null default 'sublet' check (kind in ('sublet','takeover')),
  space         text not null default 'room' check (space in ('room','unit')),
  title         text not null check (char_length(title) between 4 and 80),
  building_id   int,                        -- id from data/listings.json, when it is a known building
  building_name text,
  address       text not null check (char_length(address) between 3 and 120),
  unit          text,                       -- shown only after the viewer signs in
  lat           double precision not null,
  lng           double precision not null,
  beds          int not null check (beds between 0 and 8),
  baths         numeric(3,1),
  price         int not null check (price between 50 and 6000),      -- per month, what the subletter pays
  orig_price    int check (orig_price is null or orig_price between 50 and 6000),
  start_date    date not null,
  end_date      date not null,
  furnished     boolean not null default false,
  utilities     boolean not null default false,
  roommates     text,
  description   text not null check (char_length(description) between 20 and 2000),
  photos        text[] not null default '{}',
  contact_name  text,
  has_lease_doc boolean not null default false,
  lease_verified boolean not null default false,   -- set by an admin after checking the lease proof
  flags         text[] not null default '{}',      -- scam-check results
  status        text not null default 'live' check (status in ('live','review','taken','removed')),
  constraint dates_ok check (end_date > start_date)
);
alter table public.sublets add column if not exists lease_path text;   -- private: where the lease proof is stored
create index if not exists sublets_live on public.sublets (status, end_date);

-- Penn State's local date (the database clock runs on UTC)
create or replace function public.local_today() returns date
language sql stable as $$ select (now() at time zone 'America/New_York')::date $$;

-- 2. Reports from students ------------------------------------------------
create table if not exists public.sublet_reports (
  id         bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  sublet_id  bigint not null references public.sublets(id) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  reason     text not null check (char_length(reason) between 3 and 500),
  unique (sublet_id, user_id)
);

-- 3. Helper: is the signed-in person on a confirmed Penn State email? ------
create or replace function public.is_psu() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(lower(auth.jwt() ->> 'email') ~ '^[^@]+@psu\.edu$', false)
     and exists (select 1 from auth.users u where u.id = auth.uid() and u.email_confirmed_at is not null)
$$;

-- How many files the signed-in person has stored in a bucket (used by the upload limit)
create or replace function public.my_file_count(bucket text) returns int
language sql stable security definer set search_path = public, storage as $$
  select count(*)::int from storage.objects o
   where o.bucket_id = bucket and (storage.foldername(o.name))[1] = auth.uid()::text
$$;
revoke all on function public.my_file_count(text) from public, anon;
grant execute on function public.my_file_count(text) to authenticated;

-- Site switches. Change them on rhedr.com/admin (or here in Table Editor, table site_settings).
create table if not exists public.site_settings (
  id                   int primary key default 1 check (id = 1),
  lease_proof_required boolean not null default false,  -- false: optional, with a Lease checked badge. true: every post needs one and waits for the check
  auto_approve_green   boolean not null default false,  -- true: when the AI check finds everything matches, the badge goes on without waiting for you
  updated_at           timestamptz not null default now()
);
insert into public.site_settings (id) values (1) on conflict (id) do nothing;
alter table public.site_settings enable row level security;
drop policy if exists "settings: anyone can read" on public.site_settings;
create policy "settings: anyone can read" on public.site_settings for select to anon, authenticated using (true);
grant select on public.site_settings to anon, authenticated;
create or replace function public.lease_required() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select lease_proof_required from public.site_settings where id = 1), false) $$;

-- 4. Scam checks, run by the database on every new or edited listing -------
-- The street address is public, but the unit, apartment and floor are private (only the two students who agree on
-- Rhedr see them, and the sublease). If someone types them into the address ("123 W Beaver Ave Apt 4B",
-- "..., 3rd floor"), they're moved to the private unit field. Returns {street, unit} (unit null if none).
-- Names that try to look official ("Rhedr Support", "Penn State Housing", "Admin"). Anyone signed in with an
-- @rhedr.com email may use them. Look-alike spellings (Rh3dr, P.e.n.n S-t-a-t-e) are caught too.
create or replace function public.name_looks_official(p_name text) returns boolean
language sql stable set search_path = public as $$
  with n as (select translate(lower(coalesce(p_name, '')), '0134578@$!|', 'oieastbasii') as t)
  select coalesce(lower(auth.jwt() ->> 'email') !~ '@rhedr\.com$', true) and (
           regexp_replace(t, '[^a-z]', '', 'g') ~ '(rhedr|rheder|pennstate|psuhousing|universitypark|offcampusliving|moderator|customerservice|helpdesk|verification|trustandsafety)'
        or t ~ '(^|[^a-z])(admin|administrator|support|staff|team|official|security|verify|verified|psu|mod|help ?desk|housing office)([^a-z]|$)')
    from n $$;

create or replace function public.split_unit(p_addr text) returns text[]
language plpgsql immutable set search_path = public as $$
declare m text[];
begin
  m := regexp_match(coalesce(p_addr, ''),
    '^(.*?)[\s,]+((?:apt|apartment|unit|suite|ste|rm|room|fl|flr|floor|bldg|building)\.?\s*#?\s*[a-z0-9-]{1,8}|#\s*[a-z0-9-]{1,8}|\d{1,2}(?:st|nd|rd|th)\s+(?:fl|flr|floor)\.?)\s*$', 'i');
  if m is null or char_length(trim(m[1])) < 3 or m[1] !~ '\d' then return array[p_addr, null]; end if;   -- the street part needs its house number
  return array[trim(both ' ,' from m[1]), m[2]];
end $$;

create or replace function public.sublet_checks() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  txt text := lower(coalesce(new.title,'') || ' ' || coalesce(new.description,'') || ' ' || coalesce(new.roommates,''));
  f text[] := '{}';
  active int;
  p text;
begin
  -- people outside Penn State can't post
  if not public.is_psu() then raise exception 'Sign in with a confirmed @psu.edu email to post'; end if;
  new.user_id := auth.uid();
  -- unit or floor typed into the public address goes to the private unit field
  if (public.split_unit(new.address))[2] is not null then
    new.unit := left(concat_ws(', ', nullif(trim(new.unit), ''), (public.split_unit(new.address))[2]), 40);
    new.address := (public.split_unit(new.address))[1];
  end if;
  if (tg_op = 'INSERT' or new.contact_name is distinct from old.contact_name) and public.name_looks_official(new.contact_name) then
    raise exception 'Pick a different name: names can''t include Rhedr, Penn State, PSU, admin, support or staff'; end if;
  -- only an admin (in the dashboard) can set these
  if tg_op = 'INSERT' then new.lease_verified := false; new.created_at := now();
  else new.lease_verified := old.lease_verified; new.created_at := old.created_at; end if;

  -- the pin has to be in the State College area
  if new.lat not between 40.70 and 40.90 or new.lng not between -78.05 and -77.70 then
    raise exception 'That address is not in the State College area'; end if;

  -- photos: at most 10, and each one must be a file this person uploaded to sublet-photos
  if tg_op = 'INSERT' or new.photos is distinct from old.photos then
    if coalesce(array_length(new.photos, 1), 0) > 10 then raise exception 'Up to 10 photos per sublet'; end if;
    foreach p in array new.photos loop
      if p !~ ('^https://[a-z0-9]+\.supabase\.co/storage/v1/object/public/sublet-photos/' || auth.uid()::text || '/[A-Za-z0-9._-]+$')
         or not exists (select 1 from storage.objects o where o.bucket_id = 'sublet-photos'
                          and o.name = substring(p from '/sublet-photos/(.+)$')) then
        raise exception 'Photos have to be uploaded through the site'; end if;
    end loop;
  end if;

  -- lease proof: only counts if the file is really in this person's lease-proofs folder.
  -- A listing without one can get one later (also after a rejected proof), but a proof can't be swapped once sent.
  if tg_op = 'INSERT' or (not old.has_lease_doc and new.lease_path is distinct from old.lease_path) then
    new.has_lease_doc := new.lease_path is not null
      and (storage.foldername(new.lease_path))[1] = auth.uid()::text
      and exists (select 1 from storage.objects o where o.bucket_id = 'lease-proofs' and o.name = new.lease_path);
    if not new.has_lease_doc then new.lease_path := null; end if;
  else new.has_lease_doc := old.has_lease_doc; new.lease_path := old.lease_path; end if;
  -- the lease proof was for one place: moving the listing (address, unit, building or pin) takes the
  -- "Lease checked" badge off, and the poster can send proof for the new place
  if tg_op = 'UPDATE' and old.lease_verified
     and (new.address is distinct from old.address or new.unit is distinct from old.unit
          or new.building_id is distinct from old.building_id or new.lat is distinct from old.lat or new.lng is distinct from old.lng) then
    new.lease_verified := false; new.has_lease_doc := false; new.lease_path := null;
  end if;
  -- when lease proof is required (site_settings), a post needs one and stays hidden until it's checked
  if tg_op = 'INSERT' and public.lease_required() then
    if not new.has_lease_doc then raise exception 'Add proof that you live there (a lease page or a bill) to post a sublet'; end if;
    new.status := 'review';
  end if;

  if txt ~ '(western union|moneygram|wire (the|a|me)|wire transfer|gift ?card|bitcoin|crypto|usdt|cashier.?s check|money order)' then f := array_append(f, 'payment'); end if;
  if txt ~ '(whats ?app|telegram|signal app|text me at|kik)' then f := array_append(f, 'offsite'); end if;
  if txt ~ '(out of (the )?(country|state)|overseas|abroad|military deploy|missionary|god bless|can.?t show|no viewing|keys? (will be )?(mailed|shipped|sent))' then f := array_append(f, 'story'); end if;
  if txt ~ '(deposit|pay|payment).{0,40}(before|to hold|first|today)' then f := array_append(f, 'deposit'); end if;
  if new.orig_price is not null and new.price < new.orig_price * 0.35 then f := array_append(f, 'price'); end if;

  if tg_op = 'INSERT' then
    select count(*) into active from public.sublets s where s.user_id = auth.uid() and s.status in ('live','review') and s.end_date >= public.local_today();
    if active >= 3 then raise exception 'You already have 3 active sublets. Mark one as taken first.'; end if;
    if (select count(*) from public.sublets s where s.user_id = auth.uid() and s.created_at > now() - interval '1 day') >= 5 then
      raise exception 'Too many posts today. Try again tomorrow.'; end if;
  end if;

  if tg_op = 'UPDATE' and 'reported' = any(old.flags) then f := array_append(f, 'reported'); end if;
  new.flags := f;
  -- listings that trip a payment, off-site or story check wait for an admin
  if new.status = 'live' and (f && array['payment','offsite','story','deposit']) then new.status := 'review'; end if;
  -- a listing waiting for review or removed by an admin stays that way; only an admin (in the dashboard) can change it.
  -- The poster can still delete it.
  if tg_op = 'UPDATE' and old.status in ('review','removed') then new.status := old.status; end if;
  return new;
end $$;
drop trigger if exists sublet_checks on public.sublets;
create trigger sublet_checks before insert or update on public.sublets
  for each row when (current_user in ('authenticated','anon')) execute function public.sublet_checks();
-- listings posted before the unit rule: move a unit or floor out of the public address (safe to run again)
update public.sublets set unit = left(concat_ws(', ', nullif(trim(unit), ''), (public.split_unit(address))[2]), 40),
       address = (public.split_unit(address))[1]
 where (public.split_unit(address))[2] is not null;

-- 5. Three reports from different students hide a listing until an admin looks
create or replace function public.sublet_reported() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from public.sublet_reports r where r.sublet_id = new.sublet_id) >= 3 then
    update public.sublets set status = 'review', flags = array_append(flags, 'reported')
     where id = new.sublet_id and status = 'live';
  end if;
  return new;
end $$;
drop trigger if exists sublet_reported on public.sublet_reports;
create trigger sublet_reported after insert on public.sublet_reports
  for each row execute function public.sublet_reported();

-- 6. Contact details: only signed-in Penn State students can see them --------
-- The poster's name and unit only. Emails are never shown here: they're shared in the chat once both students sign
-- the sublease (messaging.sql has the same definition, so running the files in any order is safe).
drop function if exists public.sublet_contact(bigint);
create or replace function public.sublet_contact(sid bigint)
returns table (contact_name text, unit text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_psu() and not public.is_admin() then raise exception 'Sign in with your Penn State email to see this'; end if;
  -- the unit and floor stay private: only the poster sees them here. The other student sees them once both sign
  -- (chat_contact in messaging.sql), and in the sublease they sign.
  return query select s.contact_name, case when s.user_id = auth.uid() then s.unit end
                 from public.sublets s where s.id = sid and s.status = 'live';
end $$;
revoke all on function public.sublet_contact(bigint) from public, anon;
grant execute on function public.sublet_contact(bigint) to authenticated;

-- 7. Public view: what anyone browsing can see (no email, no unit number) ---
create or replace view public.sublets_public with (security_invoker = false) as
  select id, created_at, kind, space, title, building_id, building_name, address, lat, lng, beds, baths,
         price, orig_price, start_date, end_date, furnished, utilities, roommates, description, photos,
         contact_name, has_lease_doc, lease_verified
    from public.sublets
   where status = 'live' and end_date >= public.local_today();
grant select on public.sublets_public to anon, authenticated;

-- 8. Row level security -----------------------------------------------------
alter table public.sublets enable row level security;
alter table public.sublet_reports enable row level security;

drop policy if exists "own sublets: read" on public.sublets;
create policy "own sublets: read" on public.sublets for select to authenticated using (user_id = auth.uid());
drop policy if exists "own sublets: add" on public.sublets;
create policy "own sublets: add" on public.sublets for insert to authenticated with check (user_id = auth.uid() and public.is_psu());
drop policy if exists "own sublets: edit" on public.sublets;
create policy "own sublets: edit" on public.sublets for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "own sublets: delete" on public.sublets;
create policy "own sublets: delete" on public.sublets for delete to authenticated using (user_id = auth.uid());

drop policy if exists "reports: add" on public.sublet_reports;
create policy "reports: add" on public.sublet_reports for insert to authenticated with check (user_id = auth.uid() and public.is_psu());

revoke all on public.sublets from anon;
grant select, insert, update, delete on public.sublets to authenticated;
grant insert on public.sublet_reports to authenticated;

-- 9. Photo storage ------------------------------------------------------------
-- sublet-photos: public pictures. lease-proofs: private, only you (the admin) can open them in the dashboard.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('sublet-photos','sublet-photos', true, 3145728, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('lease-proofs','lease-proofs', false, 5242880, array['image/jpeg','image/png','image/webp','application/pdf'])
on conflict (id) do nothing;

drop policy if exists "sublet photos: upload own" on storage.objects;
create policy "sublet photos: upload own" on storage.objects for insert to authenticated
  with check (bucket_id in ('sublet-photos','lease-proofs') and (storage.foldername(name))[1] = auth.uid()::text and public.is_psu()
              -- upload limits per student: 40 photos (3 listings x 10, plus spares), 10 lease proofs
              and public.my_file_count(bucket_id) < case bucket_id when 'sublet-photos' then 40 else 10 end);
-- students can see their own files (Supabase needs this to delete them when a sublet is deleted)
drop policy if exists "sublet photos: read own" on storage.objects;
create policy "sublet photos: read own" on storage.objects for select to authenticated
  using (bucket_id in ('sublet-photos','lease-proofs') and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "sublet photos: delete own" on storage.objects;
create policy "sublet photos: delete own" on storage.objects for delete to authenticated
  using (bucket_id in ('sublet-photos','lease-proofs') and (storage.foldername(name))[1] = auth.uid()::text);

-- Who can review lease proofs (rhedr.com/admin). Any confirmed email listed here, for example boaz@rhedr.com.
create table if not exists public.admins (
  email      text primary key check (email = lower(email)),
  created_at timestamptz not null default now()
);
alter table public.admins enable row level security;   -- no policies: only the dashboard can read or change it
insert into public.admins (email) values ('boaz@rhedr.com') on conflict do nothing;

-- 10. Only psu.edu emails (and the admins above) can make an account -----------------------------------
-- Supabase calls this before it creates a new user (and before it emails a code).
-- Turn it on in the dashboard: Authentication, Auth Hooks, Before User Created (see SUBLETS-SETUP.md).
create or replace function public.hook_psu_only(event jsonb) returns jsonb
language plpgsql as $$
begin
  -- psu.edu students, plus the admin emails listed in public.admins (like boaz@rhedr.com)
  if coalesce(lower(event -> 'user' ->> 'email'), '') ~ '^[^@]+@psu\.edu$'
     or exists (select 1 from public.admins a where a.email = lower(event -> 'user' ->> 'email')) then
    return '{}'::jsonb;
  end if;
  return jsonb_build_object('error', jsonb_build_object(
    'http_code', 403, 'message', 'Only Penn State (@psu.edu) emails can sign up.'));
end $$;
grant execute on function public.hook_psu_only(jsonb) to supabase_auth_admin;
grant usage on schema public to supabase_auth_admin;
grant select on public.admins to supabase_auth_admin;
drop policy if exists "admins: sign-up hook can read" on public.admins;
create policy "admins: sign-up hook can read" on public.admins for select to supabase_auth_admin using (true);
revoke execute on function public.hook_psu_only(jsonb) from public, anon, authenticated;

-- 11. Lease checks -------------------------------------------------------------
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admins a join auth.users u on lower(u.email) = a.email
                  where u.id = auth.uid() and u.email_confirmed_at is not null
                    and a.email = lower(auth.jwt() ->> 'email')) $$;
-- admins, or the check-lease Edge Function (which runs with the service role key)
create or replace function public.can_review() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(auth.jwt() ->> 'role', '') = 'service_role' or coalesce(current_setting('role', true), '') = 'service_role'
      or public.is_admin() $$;

-- One row per lease proof sent. The file itself is deleted once it's been checked; the row keeps what was read from it.
create table if not exists public.lease_checks (
  id              bigint generated always as identity primary key,
  created_at      timestamptz not null default now(),
  sublet_id       bigint not null references public.sublets(id) on delete cascade,
  user_id         uuid not null references auth.users(id) on delete cascade,
  file_path       text,                          -- in the lease-proofs bucket; empty once the file is deleted
  result          text not null default 'waiting' check (result in ('waiting','green','yellow','red')),
  reasons         text[] not null default '{}',  -- why it is yellow or red
  extracted       jsonb,                         -- what the AI read: address, dates, rent (names are dropped after the decision)
  ai_checked_at   timestamptz,
  decision        text check (decision in ('approved','rejected')),
  decided_at      timestamptz,
  decided_by      text,
  note            text,                          -- shown to the poster when a proof is rejected
  file_deleted_at timestamptz
);
create index if not exists lease_checks_open on public.lease_checks (decision, created_at);
alter table public.lease_checks enable row level security;   -- no policies: read through the functions below

-- Real rents seen per building. Every checked lease adds one. Private.
create table if not exists public.building_prices (
  id          bigint generated always as identity primary key,
  created_at  timestamptz not null default now(),
  building_id int not null,                 -- id from data/listings.json
  beds        int,
  rent        int not null,                 -- per month
  per_person  boolean not null default true,
  lease_start date,
  lease_end   date,
  source      text not null,                -- 'lease' (read from a checked lease) or 'poster' (the poster's own number, on a checked listing)
  sublet_id   bigint references public.sublets(id) on delete set null
);
alter table public.building_prices enable row level security;   -- no policies: dashboard only

-- A new lease proof on a listing opens a check
create or replace function public.lease_check_open() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.has_lease_doc and new.lease_path is not null and (tg_op = 'INSERT' or not old.has_lease_doc) then
    insert into public.lease_checks (sublet_id, user_id, file_path) values (new.id, new.user_id, new.lease_path);
  end if;
  return new;
end $$;
drop trigger if exists lease_check_open on public.sublets;
create trigger lease_check_open after insert or update of has_lease_doc, lease_path on public.sublets
  for each row execute function public.lease_check_open();
-- proofs sent before lease checks existed
insert into public.lease_checks (sublet_id, user_id, file_path)
  select s.id, s.user_id, s.lease_path from public.sublets s
   where s.has_lease_doc and not s.lease_verified and s.lease_path is not null
     and not exists (select 1 from public.lease_checks c where c.sublet_id = s.id);

-- Approve or reject a proof. Returns the file to delete from storage (the caller deletes it, then calls lease_file_deleted).
create or replace function public.lease_decide(p_check bigint, p_approve boolean, p_note text default null)
returns text language plpgsql security definer set search_path = public as $$
declare c public.lease_checks; s public.sublets; r numeric; pp boolean;
begin
  if not public.can_review() then raise exception 'Only Rhedr admins can do this'; end if;
  select * into c from public.lease_checks where id = p_check for update;
  if not found then raise exception 'That lease check no longer exists'; end if;
  if c.decision is not null then return c.file_path; end if;
  select * into s from public.sublets where id = c.sublet_id for update;
  update public.lease_checks
     set decision = case when p_approve then 'approved' else 'rejected' end, decided_at = now(),
         decided_by = coalesce(auth.jwt() ->> 'email', 'automatic'), note = nullif(trim(p_note), ''),
         extracted = extracted - 'tenant_names'
   where id = p_check;
  if p_approve then
    update public.sublets set lease_verified = true, lease_path = null,
           -- a listing that only waited for its lease check goes live
           status = case when status = 'review'
                          and not (flags && array['payment','offsite','story','deposit','reported']) then 'live' else status end
     where id = s.id;
    if s.building_id is not null then
      r := case when coalesce(c.extracted ->> 'monthly_rent', '') ~ '^[0-9]+(\.[0-9]+)?$' then (c.extracted ->> 'monthly_rent')::numeric end;
      pp := coalesce((c.extracted ->> 'rent_is_per_person')::boolean, true);
      if r between 50 and 20000 then
        insert into public.building_prices (building_id, beds, rent, per_person, lease_start, lease_end, source, sublet_id)
        values (s.building_id, s.beds, round(r), pp,
                case when coalesce(c.extracted ->> 'lease_start', '') ~ '^\d{4}-\d{2}-\d{2}$' then (c.extracted ->> 'lease_start')::date end,
                case when coalesce(c.extracted ->> 'lease_end', '') ~ '^\d{4}-\d{2}-\d{2}$' then (c.extracted ->> 'lease_end')::date end,
                'lease', s.id);
      elsif s.orig_price is not null then
        insert into public.building_prices (building_id, beds, rent, per_person, source, sublet_id)
        values (s.building_id, s.beds, s.orig_price, true, 'poster', s.id);
      end if;
    end if;
  else
    -- the poster can send a new proof from My sublets
    update public.sublets set has_lease_doc = false, lease_verified = false, lease_path = null where id = s.id;
  end if;
  return c.file_path;
end $$;

create or replace function public.lease_file_deleted(p_check bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.can_review() then raise exception 'Only Rhedr admins can do this'; end if;
  update public.lease_checks set file_path = null, file_deleted_at = now() where id = p_check;
end $$;

-- Files that should be deleted now: proofs already decided, and proofs nobody checked within 30 days (rejected first).
create or replace function public.lease_files_to_delete()
returns table (check_id bigint, file_path text)
language plpgsql security definer set search_path = public as $$
declare x record;
begin
  if not public.can_review() then raise exception 'Only Rhedr admins can do this'; end if;
  for x in select id from public.lease_checks where decision is null and created_at < now() - interval '30 days' loop
    perform public.lease_decide(x.id, false, 'We couldn''t check this proof in time. You can send it again.');
  end loop;
  return query select c.id, c.file_path from public.lease_checks c where c.decision is not null and c.file_path is not null;
end $$;

-- The review list for rhedr.com/admin
create or replace function public.lease_queue(p_done boolean default false)
returns table (check_id bigint, created_at timestamptz, result text, reasons text[], extracted jsonb, ai_checked_at timestamptz,
               decision text, decided_at timestamptz, note text, file_path text,
               sublet_id bigint, title text, kind text, space text, building_id int, building_name text, address text, unit text,
               beds int, price int, orig_price int, start_date date, end_date date, contact_name text, status text, email text)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Only Rhedr admins can see this'; end if;
  return query
    select c.id, c.created_at, c.result, c.reasons, c.extracted, c.ai_checked_at, c.decision, c.decided_at, c.note, c.file_path,
           s.id, s.title, s.kind, s.space, s.building_id, s.building_name, s.address, s.unit, s.beds, s.price, s.orig_price,
           s.start_date, s.end_date, s.contact_name, s.status, u.email::text
      from public.lease_checks c join public.sublets s on s.id = c.sublet_id join auth.users u on u.id = c.user_id
     where (c.decision is null) <> p_done
     order by case when p_done then extract(epoch from c.decided_at) * -1 else extract(epoch from c.created_at) end
     limit 100;
end $$;

-- Change the switches from rhedr.com/admin
create or replace function public.set_lease_settings(p_required boolean, p_auto_green boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Only Rhedr admins can do this'; end if;
  update public.site_settings set lease_proof_required = p_required, auto_approve_green = p_auto_green, updated_at = now() where id = 1;
end $$;

-- What the poster sees about their own proofs (only the outcome and the note, never the AI's reasons)
create or replace function public.my_lease_checks()
returns table (sublet_id bigint, decision text, note text, created_at timestamptz)
language sql stable security definer set search_path = public as $$
  select distinct on (c.sublet_id) c.sublet_id, c.decision, c.note, c.created_at
    from public.lease_checks c where c.user_id = auth.uid()
   order by c.sublet_id, c.created_at desc $$;

revoke all on function public.lease_decide(bigint, boolean, text) from public, anon;
revoke all on function public.lease_file_deleted(bigint) from public, anon;
revoke all on function public.lease_files_to_delete() from public, anon;
revoke all on function public.lease_queue(boolean) from public, anon;
revoke all on function public.set_lease_settings(boolean, boolean) from public, anon;
revoke all on function public.my_lease_checks() from public, anon;
grant execute on function public.lease_decide(bigint, boolean, text) to authenticated, service_role;
grant execute on function public.lease_file_deleted(bigint) to authenticated, service_role;
grant execute on function public.lease_files_to_delete() to authenticated, service_role;
grant execute on function public.lease_queue(boolean) to authenticated;
grant execute on function public.set_lease_settings(boolean, boolean) to authenticated;
grant execute on function public.my_lease_checks() to authenticated;

-- Admins can open and delete lease proofs (the admin page shows each file through a link that works for 5 minutes)
drop policy if exists "lease proofs: admin read" on storage.objects;
create policy "lease proofs: admin read" on storage.objects for select to authenticated
  using (bucket_id = 'lease-proofs' and public.is_admin());
drop policy if exists "lease proofs: admin delete" on storage.objects;
create policy "lease proofs: admin delete" on storage.objects for delete to authenticated
  using (bucket_id = 'lease-proofs' and public.is_admin());

-- 12. Sublet alerts (saved searches) --------------------------------------------
-- A student saves a search on the Sublets page and gets an email when a new sublet matches it.
-- The send-alerts Edge Function (supabase/functions/send-alerts) sends the emails through Resend.
-- It runs every 15 minutes (section 13 below). Daily alerts go out once a day after 8 AM Penn State time.

-- When each listing became visible, and when it got the Lease checked badge (alerts only send what's new)
alter table public.sublets add column if not exists live_at timestamptz;
alter table public.sublets add column if not exists lease_checked_at timestamptz;
update public.sublets set live_at = created_at where live_at is null and status = 'live';
update public.sublets set lease_checked_at = created_at where lease_checked_at is null and lease_verified;
create or replace function public.sublet_times() returns trigger
language plpgsql as $$
begin
  if new.status = 'live' and (tg_op = 'INSERT' or old.status <> 'live') then new.live_at := now(); end if;
  if new.lease_verified and (tg_op = 'INSERT' or not old.lease_verified) then new.lease_checked_at := now(); end if;
  if tg_op = 'UPDATE' and new.status = 'live' and old.status = 'live' then new.live_at := old.live_at; end if;
  if tg_op = 'UPDATE' and new.lease_verified and old.lease_verified then new.lease_checked_at := old.lease_checked_at; end if;
  return new;
end $$;
-- runs for everyone (students, admins, the dashboard), after the scam checks have set the status
drop trigger if exists zz_sublet_times on public.sublets;
create trigger zz_sublet_times before insert or update on public.sublets
  for each row execute function public.sublet_times();

create table if not exists public.saved_searches (
  id            bigint generated always as identity primary key,
  created_at    timestamptz not null default now(),
  user_id       uuid not null default auth.uid() references auth.users(id) on delete cascade,
  label         text not null default 'My sublet alert' check (char_length(label) between 1 and 60),
  kind          text check (kind in ('sublet','takeover')),     -- empty: both
  space         text check (space in ('room','unit')),          -- empty: both
  beds          int check (beds between 0 and 4),               -- bedrooms in the unit; 4 means 4 or more; empty: any
  max_price     int check (max_price between 50 and 6000),      -- per month
  max_walk_min  int check (max_walk_min between 5 and 60),      -- minutes walking from Old Main (about 20 minutes a mile)
  move_in_by    date,                                           -- the sublet starts on or before this day
  stay_until    date,                                           -- the sublet lasts until at least this day
  query         text check (char_length(query) <= 60),          -- building or street words
  lease_only    boolean not null default true,                  -- only sublets with the Lease checked badge
  frequency     text not null default 'daily' check (frequency in ('daily','instant')),
  active        boolean not null default true,
  last_sent_at  timestamptz,
  token         uuid not null default gen_random_uuid() unique  -- for the unsubscribe link in each email
);
create index if not exists saved_searches_active on public.saved_searches (active, frequency);

-- Which sublet was sent to whom, so nobody gets the same sublet twice
create table if not exists public.alert_sends (
  id         bigint generated always as identity primary key,
  sent_at    timestamptz not null default now(),
  search_id  bigint references public.saved_searches(id) on delete set null,
  user_id    uuid not null references auth.users(id) on delete cascade,
  sublet_id  bigint not null references public.sublets(id) on delete cascade,
  unique (user_id, sublet_id)
);
alter table public.alert_sends enable row level security;   -- no policies: only the send-alerts function writes it

-- Students manage their own saved searches. Up to 5 turned on at once.
create or replace function public.saved_search_checks() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_psu() and not public.is_admin() then raise exception 'Sign in with your Penn State email to save a search'; end if;
  new.user_id := auth.uid();
  if tg_op = 'INSERT' then
    new.created_at := now(); new.last_sent_at := null; new.token := gen_random_uuid();
  else
    new.created_at := old.created_at; new.token := old.token; new.last_sent_at := old.last_sent_at;
    -- an alert turned back on only sends what's new from now on
    if new.active and not old.active then new.created_at := now(); end if;
  end if;
  new.label := coalesce(nullif(trim(new.label), ''), 'My sublet alert');
  new.query := nullif(trim(new.query), '');
  if new.move_in_by is not null and new.stay_until is not null and new.stay_until < new.move_in_by then
    raise exception 'The "stay until" day has to be after the move-in day'; end if;
  if new.active and (tg_op = 'INSERT' or not old.active)
     and (select count(*) from public.saved_searches s where s.user_id = auth.uid() and s.active and s.id <> coalesce(new.id, -1)) >= 5 then
    raise exception 'You can have 5 alerts on at once. Turn one off first.'; end if;
  return new;
end $$;
drop trigger if exists saved_search_checks on public.saved_searches;
create trigger saved_search_checks before insert or update on public.saved_searches
  for each row when (current_user in ('authenticated','anon')) execute function public.saved_search_checks();

alter table public.saved_searches enable row level security;
drop policy if exists "own searches: read" on public.saved_searches;
create policy "own searches: read" on public.saved_searches for select to authenticated using (user_id = auth.uid());
drop policy if exists "own searches: add" on public.saved_searches;
create policy "own searches: add" on public.saved_searches for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "own searches: edit" on public.saved_searches;
create policy "own searches: edit" on public.saved_searches for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "own searches: delete" on public.saved_searches;
create policy "own searches: delete" on public.saved_searches for delete to authenticated using (user_id = auth.uid());
revoke all on public.saved_searches from anon;
grant select, insert, update, delete on public.saved_searches to authenticated;

-- Search words: the same rules as search.js (the search box on the Penn State and Sublets pages).
-- Lowercase, no accents, no apostrophes, & is "and", anything else that isn't a letter or digit splits words.
create or replace function public.search_norm(t text) returns text
language sql immutable as $$
  select btrim(regexp_replace(replace(regexp_replace(
           translate(lower(coalesce(t, '')), 'áàâäãåāéèêëēíìîïīóòôöõøōúùûüūñçýÿ', 'aaaaaaaeeeeeiiiiioooooooouuuuuncyy'),
           '[''’‘`]', '', 'g'), '&', ' and '), '[^a-z0-9]+', ' ', 'g'))
$$;
-- Does the text match what was typed? Every typed word must start a word of the text (or its short/long street
-- form, "ave" = "avenue"), or be a plural of one (-s, -es), or (4+ letters) run across words ("cospace" = "co.space").
-- Filler words are skipped unless that's all there is. A single letter followed by more words must be a whole word.
create or replace function public.search_match(t text, q text) returns boolean
language sql immutable as $$
  with syn(a, b) as (values ('ave','avenue'),('st','street'),('dr','drive'),('rd','road'),('blvd','boulevard'),('ln','lane'),
         ('pkwy','parkway'),('ct','court'),('pl','place'),('ter','terrace'),('cir','circle'),('hwy','highway'),('sq','square'),
         ('mt','mount'),('n','north'),('s','south'),('e','east'),('w','west'),('apt','apartment'),('apts','apartments'),
         ('bldg','building'),('townhouse','townhome'),('townhouses','townhomes'),('psu','penn')),
  w as (select x, i from unnest(string_to_array(nullif(public.search_norm(t), ''), ' ')) with ordinality u(x, i)),
  h as (select x from w union select syn.b from w join syn on syn.a = w.x union select syn.a from w join syn on syn.b = w.x),
  sp as (select string_agg(w2.x, '' order by w2.i) s from w w1 join w w2 on w2.i >= w1.i group by w1.i),
  qt as (select x, i from unnest(string_to_array(nullif(public.search_norm(q), ''), ' ')) with ordinality u(x, i)),
  stop(x) as (values ('the'),('a'),('an'),('at'),('on'),('of'),('in'),('and'),('near'),('by')),
  k as (select x, i from qt where x not in (select x from stop)
        union all select x, i from qt where not exists (select 1 from qt where x not in (select x from stop))),
  kn as (select x, row_number() over (order by i) n, count(*) over () c from k)
  select coalesce(bool_and(
           case when length(kn.x) = 1 and kn.n < kn.c then exists (select 1 from h where h.x = kn.x)
           else exists (select 1 from h where starts_with(h.x, kn.x))
             or (length(kn.x) > 3 and right(kn.x, 1) = 's' and exists (select 1 from h where starts_with(h.x, left(kn.x, -1))))
             or (length(kn.x) > 4 and right(kn.x, 2) = 'es' and exists (select 1 from h where starts_with(h.x, left(kn.x, -2))))
             or (length(kn.x) >= 4 and exists (select 1 from sp where starts_with(sp.s, kn.x))) end), true)
  from kn
$$;

-- Does a sublet match a saved search? (The Sublets page runs the same rules to show "N match right now".)
create or replace function public.search_matches(a public.saved_searches, s public.sublets) returns boolean
language sql immutable as $$
  select (a.kind is null or s.kind = a.kind)
     and (a.space is null or s.space = a.space)
     and (a.beds is null or (case when a.beds >= 4 then s.beds >= 4 else s.beds = a.beds end))
     and (a.max_price is null or s.price <= a.max_price)
     and (a.move_in_by is null or s.start_date <= a.move_in_by)
     and (a.stay_until is null or s.end_date >= a.stay_until)
     and (not a.lease_only or s.lease_verified)
     and (a.query is null or public.search_match(concat_ws(' ', s.title, s.address, s.building_name, 'State College PA'), a.query))
     -- walking minutes from Old Main (40.79647, -77.86279), about 20 minutes a mile, like the Sublets page shows
     and (a.max_walk_min is null or 20 * 3958.8 * 2 * asin(sqrt(
            power(sin(radians(s.lat - 40.79647) / 2), 2)
            + cos(radians(40.79647)) * cos(radians(s.lat)) * power(sin(radians(s.lng + 77.86279) / 2), 2))) <= a.max_walk_min)
$$;

-- What the send-alerts function should email now: new matches for alerts that are due, best first
-- (Lease checked first, then the cheaper one). Only the service role (the Edge Function) can call it.
create or replace function public.alerts_due()
returns table (search_id bigint, user_id uuid, email text, token uuid, label text, frequency text,
               sublet_id bigint, title text, kind text, space text, building_name text, address text,
               beds int, baths numeric, price int, orig_price int, start_date date, end_date date,
               furnished boolean, utilities boolean, lease_verified boolean, photo text, lat double precision, lng double precision)
language sql stable security definer set search_path = public as $$
  select a.id, a.user_id, u.email::text, a.token, a.label, a.frequency,
         s.id, s.title, s.kind, s.space, s.building_name, s.address, s.beds, s.baths, s.price, s.orig_price,
         s.start_date, s.end_date, s.furnished, s.utilities, s.lease_verified, s.photos[1], s.lat, s.lng
    from public.saved_searches a
    join auth.users u on u.id = a.user_id and u.email_confirmed_at is not null
    join public.sublets s on s.status = 'live' and s.end_date >= public.local_today() and s.user_id <> a.user_id
   where a.active
     and (a.frequency = 'instant'
          or ((a.last_sent_at is null or (a.last_sent_at at time zone 'America/New_York')::date < public.local_today())
              and extract(hour from now() at time zone 'America/New_York') >= 8))
     -- only what became visible (or, for lease-checked alerts, got its badge) after the alert was saved
     and (case when a.lease_only then greatest(s.live_at, s.lease_checked_at) else s.live_at end) > a.created_at
     and public.search_matches(a, s)
     and not exists (select 1 from public.alert_sends x where x.user_id = a.user_id and x.sublet_id = s.id)
   order by a.user_id, s.lease_verified desc, s.price, s.live_at desc
$$;
revoke all on function public.alerts_due() from public, anon, authenticated;
grant execute on function public.alerts_due() to service_role;

-- The unsubscribe link in every alert email (works without signing in; the token is the key)
create or replace function public.alert_unsubscribe(p_token uuid, p_all boolean default false)
returns int language plpgsql security definer set search_path = public as $$
declare uid uuid; n int;
begin
  select a.user_id into uid from public.saved_searches a where a.token = p_token;
  if uid is null then return 0; end if;
  update public.saved_searches a set active = false
   where a.active and (a.token = p_token or (p_all and a.user_id = uid));
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.alert_unsubscribe(uuid, boolean) from public;
grant execute on function public.alert_unsubscribe(uuid, boolean) to anon, authenticated, service_role;

-- How many students are waiting for alerts, for rhedr.com/admin (demand data)
create or replace function public.alert_stats()
returns table (active_alerts bigint, students bigint, sublets_sent_7d bigint)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Only Rhedr admins can see this'; end if;
  return query select (select count(*) from public.saved_searches where active),
                      (select count(distinct user_id) from public.saved_searches where active),
                      (select count(*) from public.alert_sends where sent_at > now() - interval '7 days');
end $$;
revoke all on function public.alert_stats() from public, anon;
grant execute on function public.alert_stats() to authenticated;

-- The key the scheduled job sends to send-alerts, so nobody else can make it send. Made once, here.
create table if not exists public.alert_job (
  id     int primary key default 1 check (id = 1),
  secret text not null default encode(extensions.gen_random_bytes(24), 'hex')
);
insert into public.alert_job (id) values (1) on conflict (id) do nothing;
alter table public.alert_job enable row level security;   -- no policies: only the database and the Edge Function read it
revoke all on public.alert_job from anon, authenticated;

-- The Edge Functions (send-alerts, check-lease) sign in as service_role. This project doesn't give it
-- table access by default, so grant it here.
grant usage on schema public to service_role;
grant select, insert, update, delete on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to service_role;

-- 13. Run send-alerts every 15 minutes --------------------------------------------
-- Uses two Supabase extensions: pg_cron (scheduled jobs) and pg_net (web requests from the database).
create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;
select cron.unschedule(jobid) from cron.job where jobname = 'send-alerts';
select cron.schedule('send-alerts', '*/15 * * * *', $job$
  select net.http_post(
    url := 'https://jszujotoetfhywyshxjq.supabase.co/functions/v1/send-alerts',
    headers := jsonb_build_object('Content-Type', 'application/json',
                                  'x-rhedr-job', (select secret from public.alert_job where id = 1)),
    body := '{}'::jsonb,
    timeout_milliseconds := 60000)
$job$);

-- Z. Tidy-up the Supabase security advisor asks for (safe to run again; at the end of setup.sql, messaging.sql
-- and subleases.sql, so it's redone whichever file you run last).
--   * Website visitors never need TRUNCATE, TRIGGER or REFERENCES on any table (the API can't use them anyway).
--   * Every Rhedr function gets a fixed search_path, so nothing can slip in a look-alike function or table.
revoke truncate, trigger, references on all tables in schema public from anon, authenticated;
do $$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.prokind = 'f' and p.proconfig is null
              and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e') loop
    execute format('alter function %s set search_path = public, pg_temp', f.sig);
  end loop;
end $$;
