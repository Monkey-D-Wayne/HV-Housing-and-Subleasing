-- Rhedr: deposit protection through Stripe, a licensed payment company (moat plan step 5).
-- Run setup.sql, messaging.sql and subleases.sql first (all already ran on the live site). Then paste this whole
-- file into Supabase, SQL Editor, New query, and press Run. Running it again is safe.
--
-- OFF until Boaz turns it on. site_settings.deposits_mode:
--   'off'   (the default) nobody sees it.
--   'test'  only subleases where one of the two students is a Rhedr admin (boaz@rhedr.com) see it, and the deposits
--           Edge Function only accepts Stripe TEST keys there. No real money moves: Stripe's test cards only.
--   'live'  everyone. Only after a lawyer has okayed the setup. The admin page can't turn this on; it's one line in
--           the SQL Editor (see SUBLETS-SETUP.md section 11), and the Edge Function also needs DEPOSITS_LIVE_APPROVED.
--
-- How it works (Rhedr never holds the money; Stripe does, in the poster's own Stripe account)
--   1. Once the landlord approved the sublease and it has a deposit, the poster taps "Get the deposit through Rhedr",
--      agrees to the deposit protection terms and sets up payouts with Stripe (Stripe's own page checks their ID and
--      bank; Rhedr never sees them). Their Stripe account is set to manual payouts, so money only leaves it when Rhedr
--      tells Stripe to.
--   2. The subtenant agrees to the terms and pays the deposit on Stripe's checkout page (card or bank account). The
--      payment goes straight into the poster's Stripe account (a Stripe "destination charge") and waits there.
--   3. The subtenant has until 48 hours after the start of move-in day (or after paying, if later) to report a problem
--      (couldn't move in, not as described, not livable). Or they tap "I moved in, all good" to release it sooner.
--   4. No problem reported: Rhedr tells Stripe to pay it out to the poster's bank. A problem reported: Boaz decides
--      on rhedr.com/admin (pay it out, refund all, or refund part). Stripe makes the refund back to the subtenant.
--   The deposits Edge Function does every Stripe call; this file keeps track of where each deposit is.
--   Nothing here changes the signed sublease's text (it says the deposit is paid to the Sublessor, which this is).

-- A. Tables ------------------------------------------------------------------------------------------
alter table public.site_settings add column if not exists deposits_mode text not null default 'off';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'site_settings_deposits_mode_check') then
    alter table public.site_settings add constraint site_settings_deposits_mode_check check (deposits_mode in ('off','test','live'));
  end if;
end $$;

-- The poster's Stripe account (one for test, one for live). Stripe keeps their ID and bank details, not Rhedr.
create table if not exists public.payout_accounts (
  user_id        uuid not null references auth.users(id) on delete cascade,
  mode           text not null check (mode in ('test','live')),
  stripe_account text unique,                 -- acct_...
  ready          boolean not null default false,   -- Stripe says it can receive the deposit and pay it out
  terms_at       timestamptz,                 -- agreed to the deposit protection terms
  terms_ip       text,
  terms_agent    text,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  primary key (user_id, mode)
);

create table if not exists public.deposits (
  id                bigint generated always as identity primary key,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  sublease_id       bigint not null references public.subleases(id) on delete restrict,   -- a money record never disappears
  mode              text not null check (mode in ('test','live')),
  amount            int not null check (amount between 1 and 12000),   -- whole dollars, the sublease's deposit
  -- paying: on Stripe's checkout page. processing: a bank payment Stripe is still confirming (a few days).
  -- held: paid, waiting in the poster's Stripe account. claimed: the subtenant reported a problem, Boaz decides.
  -- releasing / refunding: Rhedr is telling Stripe to pay out / refund (tries again every hour until Stripe says yes).
  -- released: paid out to the poster. refunded: all back to the subtenant. split: part back, the rest paid out.
  -- failed: the payment didn't go through. canceled: checkout was left without paying.
  status            text not null default 'paying' check (status in ('paying','processing','held','claimed','releasing','refunding','released','refunded','split','failed','canceled')),
  poster_account    text,                     -- the Stripe account the payment went to
  student_terms_at  timestamptz,
  student_terms_ip  text,
  student_terms_agent text,
  checkout_session  text unique,              -- cs_...
  checkout_url      text,
  payment_intent    text,                     -- pi_...
  paid_at           timestamptz,
  window_ends_at    timestamptz,              -- the last moment to report a problem
  moved_in_ok_at    timestamptz,              -- the subtenant tapped "I moved in, all good"
  claim_at          timestamptz,
  claim_reason      text check (claim_reason in ('cant_move_in','not_as_described','not_livable','other')),
  claim_text        text check (char_length(claim_text) <= 1500),
  decision          text check (decision in ('release','refund','split')),
  refund_amount     int,                      -- whole dollars back to the subtenant (refund: all, split: part)
  decided_at        timestamptz,
  decided_by        text,                     -- an admin's email, or 'auto' when the 48 hours passed
  decision_note     text check (char_length(decision_note) <= 600),
  refund_id         text,                     -- re_...
  refunded_at       timestamptz,
  payout_id         text,                     -- po_...
  paid_out_at       timestamptz,
  disputed_at       timestamptz,              -- the subtenant's bank opened a chargeback
  last_error        text,
  error_at          timestamptz,
  tries             int not null default 0,
  check (refund_amount is null or refund_amount between 1 and amount)
);
create index if not exists deposits_sublease on public.deposits (sublease_id);
-- one deposit at a time per sublease (a canceled or failed one can be tried again)
create unique index if not exists deposits_one_active on public.deposits (sublease_id) where status not in ('failed','canceled');

alter table public.payout_accounts enable row level security;   -- no policies: everything goes through the functions below
alter table public.deposits enable row level security;
revoke all on public.payout_accounts, public.deposits from anon, authenticated;
grant select, insert, update on public.payout_accounts, public.deposits to service_role;

-- B. Helpers ------------------------------------------------------------------------------------------
create or replace function public.deposits_mode() returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select deposits_mode from public.site_settings where id = 1), 'off') $$;

-- Can this sublease use deposit protection right now? (test mode: only when a Rhedr admin is one of the two students)
create or replace function public.deposit_offered(s public.subleases) returns boolean
language sql stable security definer set search_path = public as $$
  select s.status = 'approved' and coalesce(s.deposit, 0) > 0 and s.end_date > public.local_today()
     and case public.deposits_mode()
           when 'live' then true
           when 'test' then exists (select 1 from public.admins a join auth.users u on lower(u.email) = a.email
                                     where u.id in (s.poster_id, s.student_id))
           else false end $$;

create or replace function public.deposit_reason_text(r text) returns text
language sql immutable as $$
  select case r when 'cant_move_in' then 'couldn''t move in (no keys, no access, or the place isn''t available)'
                when 'not_as_described' then 'the place isn''t what the sublease and listing say'
                when 'not_livable' then 'the place isn''t safe or livable'
                else 'another problem' end $$;

-- Tell the deposits Edge Function to do the Stripe part now (it also runs every hour, so a miss is caught)
create or replace function public.deposit_kick(p_body jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform net.http_post(
    url := 'https://jszujotoetfhywyshxjq.supabase.co/functions/v1/deposits',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-rhedr-job', (select secret from public.alert_job where id = 1)),
    body := p_body,
    timeout_milliseconds := 60000);
exception when others then null;   -- never let it get in the way
end $$;

-- C. What the two students see (the Sublease screen) ----------------------------------------------------
-- null when deposit protection isn't offered for this sublease and was never used
create or replace function public.my_deposit(p_sublease bigint) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.subleases; me uuid := auth.uid(); d public.deposits; pa public.payout_accounts; m text := public.deposits_mode(); offered boolean;
begin
  select * into s from public.subleases where id = p_sublease;
  if not found or me is null or me not in (s.poster_id, s.student_id) then return null; end if;
  select * into d from public.deposits where sublease_id = s.id order by (status in ('failed','canceled')), id desc limit 1;
  offered := public.deposit_offered(s);
  if d.id is null and not offered then return null; end if;
  select * into pa from public.payout_accounts where user_id = s.poster_id and mode = coalesce(d.mode, case when m = 'live' then 'live' else 'test' end);
  return jsonb_build_object(
    'offered', offered, 'mode', coalesce(d.mode, m), 'amount', coalesce(d.amount, s.deposit),
    'i_am', case when me = s.poster_id then 'poster' else 'student' end,
    'start_date', s.start_date, 'today', public.local_today(),
    'poster_started', pa.terms_at is not null, 'poster_ready', coalesce(pa.ready, false),
    'deposit', case when d.id is null then null else jsonb_build_object(
      'id', d.id, 'status', d.status, 'paid_at', d.paid_at, 'window_ends_at', d.window_ends_at,
      'moved_in_ok_at', d.moved_in_ok_at, 'claim_at', d.claim_at, 'claim_reason', d.claim_reason,
      'claim_reason_text', public.deposit_reason_text(d.claim_reason), 'claim_text', d.claim_text,
      'decision', d.decision, 'refund_amount', d.refund_amount, 'decided_at', d.decided_at, 'decision_note', d.decision_note,
      'auto', d.decided_by = 'auto', 'refunded_at', d.refunded_at, 'paid_out_at', d.paid_out_at) end);
end $$;

-- The poster agrees to the deposit protection terms (then the Edge Function sends them to Stripe to set up payouts)
create or replace function public.deposit_poster_terms(p_sublease bigint, p_agree boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.subleases; me uuid := auth.uid(); m text := case when public.deposits_mode() = 'live' then 'live' else 'test' end;
begin
  select * into s from public.subleases where id = p_sublease;
  if not found or me is distinct from s.poster_id then raise exception 'Only the student who posted the sublet can set up the deposit payout'; end if;
  if not public.deposit_offered(s) then raise exception 'Deposit protection isn''t available for this sublease'; end if;
  if not coalesce(p_agree, false) then raise exception 'Check the box to agree to the deposit protection terms'; end if;
  insert into public.payout_accounts (user_id, mode, terms_at, terms_ip, terms_agent)
  values (me, m, now(), public.req_ip(), public.req_agent())
  on conflict (user_id, mode) do update set terms_at = now(), terms_ip = excluded.terms_ip, terms_agent = excluded.terms_agent, updated_at = now();
  perform public.sublease_log(s.id, 'poster', 'Agreed to the deposit protection terms', m || ' mode');
  return public.my_deposit(s.id);
end $$;

-- The subtenant agrees to the terms and starts paying. Returns the deposit's id; the Edge Function then makes
-- Stripe's checkout page for it.
create or replace function public.deposit_start(p_sublease bigint, p_agree boolean) returns bigint
language plpgsql security definer set search_path = public as $$
declare s public.subleases; me uuid := auth.uid(); m text := case when public.deposits_mode() = 'live' then 'live' else 'test' end;
        pa public.payout_accounts; did bigint;
begin
  select * into s from public.subleases where id = p_sublease for update;
  if not found or me is distinct from s.student_id then raise exception 'Only the subtenant can pay the deposit'; end if;
  if not public.deposit_offered(s) then raise exception 'Deposit protection isn''t available for this sublease'; end if;
  if not coalesce(p_agree, false) then raise exception 'Check the box to agree to the deposit protection terms'; end if;
  select * into pa from public.payout_accounts where user_id = s.poster_id and mode = m;
  if not coalesce(pa.ready, false) or pa.stripe_account is null then raise exception 'The poster hasn''t finished setting up the deposit payout yet'; end if;
  select id into did from public.deposits where sublease_id = s.id and status not in ('failed','canceled');
  if did is not null then
    if (select status from public.deposits where id = did) <> 'paying' then raise exception 'The deposit is already paid'; end if;
    update public.deposits set student_terms_at = now(), student_terms_ip = public.req_ip(), student_terms_agent = public.req_agent(),
           poster_account = pa.stripe_account, updated_at = now() where id = did;
    return did;
  end if;
  insert into public.deposits (sublease_id, mode, amount, poster_account, student_terms_at, student_terms_ip, student_terms_agent)
  values (s.id, m, s.deposit, pa.stripe_account, now(), public.req_ip(), public.req_agent())
  returning id into did;
  perform public.sublease_log(s.id, 'student', 'Agreed to the deposit protection terms and opened the payment page', public.sublease_money(s.deposit) || ' · ' || m || ' mode');
  return did;
end $$;

-- "I moved in, all good": the deposit goes out to the poster now
create or replace function public.deposit_ok(p_id bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d public.deposits; s public.subleases;
begin
  select * into d from public.deposits where id = p_id for update;
  select * into s from public.subleases where id = d.sublease_id;
  if d.id is null or auth.uid() is distinct from s.student_id then raise exception 'Only the subtenant can do this'; end if;
  if d.status <> 'held' then return public.my_deposit(s.id); end if;
  if public.local_today() < s.start_date then raise exception 'You can do this once you''ve moved in (from %)', public.sublease_day(s.start_date); end if;
  update public.deposits set status = 'releasing', decision = 'release', decided_at = now(), decided_by = 'subtenant', moved_in_ok_at = now(), updated_at = now() where id = p_id;
  perform public.sublease_log(s.id, 'student', 'Moved in, all good: deposit released');
  perform public.sublease_note(s.id, s.student_legal_name || ' moved in and confirmed all is good, so Rhedr is asking Stripe to pay the '
    || public.sublease_money(d.amount) || ' deposit out to ' || s.poster_legal_name || '. It usually reaches their bank in 2 business days. '
    || s.poster_legal_name || ' now holds it as the security deposit in section 6 of the sublease.');
  perform public.deposit_kick(jsonb_build_object('settle', p_id));
  return public.my_deposit(s.id);
end $$;

-- Report a problem with the move-in (until window_ends_at). The deposit stays where it is until Rhedr decides.
create or replace function public.deposit_claim(p_id bigint, p_reason text, p_text text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d public.deposits; s public.subleases; t text := left(nullif(trim(p_text), ''), 1500);
begin
  select * into d from public.deposits where id = p_id for update;
  select * into s from public.subleases where id = d.sublease_id;
  if d.id is null or auth.uid() is distinct from s.student_id then raise exception 'Only the subtenant can report a problem with the deposit'; end if;
  if d.status = 'claimed' then raise exception 'You already reported a problem. Rhedr is looking at it.'; end if;
  if d.status <> 'held' then raise exception 'The deposit is no longer waiting, so it can''t be held back now. Write to support@rhedr.com.'; end if;
  if now() > d.window_ends_at then raise exception 'The 48 hours to report a problem have passed. Write to support@rhedr.com.'; end if;
  if p_reason not in ('cant_move_in','not_as_described','not_livable','other') then raise exception 'Choose what went wrong'; end if;
  if t is null or char_length(t) < 15 then raise exception 'Tell Rhedr what happened (a few sentences)'; end if;
  update public.deposits set status = 'claimed', claim_at = now(), claim_reason = p_reason, claim_text = t, updated_at = now() where id = p_id;
  perform public.sublease_log(s.id, 'student', 'Reported a move-in problem', public.deposit_reason_text(p_reason) || ': ' || left(t, 300));
  perform public.sublease_note(s.id, s.student_legal_name || ' reported a problem with the move-in: ' || public.deposit_reason_text(p_reason)
    || '. The ' || public.sublease_money(d.amount) || ' deposit stays in Stripe until Rhedr looks at it (usually within 2 days). '
    || 'You can both add details or photos here in the chat, or write to support@rhedr.com.');
  perform public.deposit_kick(jsonb_build_object('claim', p_id));
  return public.my_deposit(s.id);
end $$;

-- D. Admin (rhedr.com/admin, Deposits) -------------------------------------------------------------------
create or replace function public.deposit_admin_list()
returns table (id bigint, created_at timestamptz, status text, mode text, amount int, sublease_id bigint, conversation_id bigint,
               address text, start_date date, end_date date, poster_name text, poster_email text, student_name text, student_email text,
               paid_at timestamptz, window_ends_at timestamptz, claim_at timestamptz, claim_reason text, claim_text text,
               decision text, refund_amount int, decided_at timestamptz, decided_by text, decision_note text,
               payment_intent text, poster_account text, refund_id text, payout_id text, paid_out_at timestamptz, refunded_at timestamptz,
               disputed_at timestamptz, last_error text, error_at timestamptz, tries int)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  return query
    select d.id, d.created_at, d.status, d.mode, d.amount, d.sublease_id, s.conversation_id, s.address, s.start_date, s.end_date,
           s.poster_legal_name, pu.email::text, s.student_legal_name, su.email::text,
           d.paid_at, d.window_ends_at, d.claim_at, public.deposit_reason_text(d.claim_reason), d.claim_text,
           d.decision, d.refund_amount, d.decided_at, d.decided_by, d.decision_note,
           d.payment_intent, d.poster_account, d.refund_id, d.payout_id, d.paid_out_at, d.refunded_at,
           d.disputed_at, d.last_error, d.error_at, d.tries
      from public.deposits d
      join public.subleases s on s.id = d.sublease_id
      left join auth.users pu on pu.id = s.poster_id
      left join auth.users su on su.id = s.student_id
     where d.status <> 'canceled' or d.created_at > now() - interval '3 days'
     order by (d.status = 'claimed') desc, (d.disputed_at is not null) desc, (d.last_error is not null and d.status in ('releasing','refunding')) desc, d.updated_at desc
     limit 300;
end $$;

-- Boaz decides a deposit: 'release' (all to the poster), 'refund' (all back to the subtenant) or 'split'
-- (p_refund dollars back, the rest to the poster). The note is shown to both students.
create or replace function public.deposit_decide(p_id bigint, p_action text, p_refund int, p_note text) returns text
language plpgsql security definer set search_path = public as $$
declare d public.deposits; s public.subleases; note text := left(nullif(trim(p_note), ''), 600); back int;
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  select * into d from public.deposits where id = p_id for update;
  if not found then raise exception 'No such deposit'; end if;
  if d.status not in ('held','claimed') then raise exception 'This deposit was already decided (%)', d.status; end if;
  if p_action not in ('release','refund','split') then raise exception 'Choose release, refund or split'; end if;
  if note is null or char_length(note) < 5 then raise exception 'Add a short reason. Both students see it.'; end if;
  back := case p_action when 'refund' then d.amount when 'split' then p_refund else null end;
  if p_action = 'split' and (back is null or back < 1 or back >= d.amount) then
    raise exception 'For a partial refund, the amount back has to be between $1 and %', public.sublease_money(d.amount - 1); end if;
  select * into s from public.subleases where id = d.sublease_id;
  update public.deposits set status = case when p_action = 'release' then 'releasing' else 'refunding' end, decision = p_action,
         refund_amount = back, decided_at = now(), decided_by = lower(auth.jwt() ->> 'email'), decision_note = note,
         last_error = null, error_at = null, tries = 0, updated_at = now()
   where id = p_id;
  perform public.sublease_log(s.id, 'admin', 'Deposit decided: ' || p_action, coalesce(public.sublease_money(back) || ' back to the subtenant · ', '') || note);
  perform public.sublease_note(s.id, 'Rhedr looked at the deposit. ' || case p_action
      when 'release' then 'The whole ' || public.sublease_money(d.amount) || ' goes to ' || s.poster_legal_name || ' (paid out in about 2 business days).'
      when 'refund' then 'The whole ' || public.sublease_money(d.amount) || ' goes back to ' || s.student_legal_name || ' (refunds take 5 to 10 business days to show up).'
      else public.sublease_money(back) || ' goes back to ' || s.student_legal_name || ' and ' || public.sublease_money(d.amount - back) || ' goes to ' || s.poster_legal_name || '.' end
    || ' Why: "' || note || '" Questions: support@rhedr.com.');
  perform public.deposit_kick(jsonb_build_object('settle', p_id));
  return 'decided';
end $$;

-- The admin page's switch: off or test. Live can only be turned on in the SQL Editor (see SUBLETS-SETUP.md 11f).
create or replace function public.deposit_set_mode(p_mode text) returns text
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  if p_mode not in ('off','test') then raise exception 'Live deposits are turned on in the SQL Editor, only after the lawyer okays them'; end if;
  if public.deposits_mode() = 'live' and p_mode = 'test' then raise exception 'Deposits are live. To turn them off, choose Off.'; end if;
  update public.site_settings set deposits_mode = p_mode, updated_at = now() where id = 1;
  return p_mode;
end $$;

-- E. For the deposits Edge Function (service role only) ---------------------------------------------------
-- Everything about one sublease's deposit setup or one deposit
create or replace function public.deposit_pack(p_sublease bigint, p_deposit bigint default null) returns jsonb
language sql stable security definer set search_path = public as $$
  with d as (select * from public.deposits where id = p_deposit),
       s as (select * from public.subleases where id = coalesce((select sublease_id from d), p_sublease))
  select jsonb_build_object(
    'd', (select to_jsonb(d) from d),
    's', (select to_jsonb(s) - 'poster_sig_ip' - 'student_sig_ip' - 'poster_sig_agent' - 'student_sig_agent' - 'landlord_ip' from s),
    'offered', (select public.deposit_offered(s) from s),
    'site_mode', public.deposits_mode(),
    'poster_email', (select email from auth.users where id = (select poster_id from s)),
    'student_email', (select email from auth.users where id = (select student_id from s)),
    'accounts', coalesce((select jsonb_agg(to_jsonb(a)) from public.payout_accounts a where a.user_id = (select poster_id from s)), '[]'::jsonb))
$$;

-- The poster's Stripe account was made, or Stripe says it can (or can't) take payments now
create or replace function public.deposit_account_set(p_user uuid, p_mode text, p_account text, p_ready boolean, p_sublease bigint default null) returns void
language plpgsql security definer set search_path = public as $$
declare was boolean;
begin
  select ready into was from public.payout_accounts where user_id = p_user and mode = p_mode;
  insert into public.payout_accounts (user_id, mode, stripe_account, ready) values (p_user, p_mode, p_account, p_ready)
  on conflict (user_id, mode) do update set stripe_account = coalesce(public.payout_accounts.stripe_account, excluded.stripe_account),
                                            ready = excluded.ready, updated_at = now();
  if p_ready and not coalesce(was, false) and p_sublease is not null then
    perform public.sublease_log(p_sublease, 'rhedr', 'Deposit payout set up with Stripe', p_mode || ' mode');
    perform public.sublease_note(p_sublease, (select poster_legal_name from public.subleases where id = p_sublease)
      || ' set up the deposit payout. ' || (select student_legal_name from public.subleases where id = p_sublease)
      || ' can now pay the deposit through Rhedr: open "Sublease" and tap "Pay the deposit".');
  end if;
end $$;

create or replace function public.deposit_session_set(p_id bigint, p_session text, p_url text) returns void
language sql security definer set search_path = public as $$
  update public.deposits set checkout_session = p_session, checkout_url = p_url, updated_at = now() where id = p_id and status = 'paying' $$;

-- Stripe says the payment went through (p_settled) or that a bank payment is on its way (not p_settled)
create or replace function public.deposit_paid(p_id bigint, p_session text, p_intent text, p_settled boolean) returns text
language plpgsql security definer set search_path = public as $$
declare d public.deposits; s public.subleases; ends timestamptz;
begin
  select * into d from public.deposits where id = p_id and checkout_session = p_session for update;
  if not found then return 'no such deposit'; end if;
  if d.status not in ('paying','processing','canceled') then return 'already ' || d.status; end if;
  select * into s from public.subleases where id = d.sublease_id;
  if not p_settled then
    if d.status = 'processing' then return 'already processing'; end if;
    update public.deposits set status = 'processing', payment_intent = p_intent, updated_at = now() where id = p_id;
    perform public.sublease_log(s.id, 'rhedr', 'Deposit paid by bank account, Stripe is confirming it', public.sublease_money(d.amount));
    perform public.sublease_note(s.id, s.student_legal_name || ' paid the ' || public.sublease_money(d.amount)
      || ' deposit from their bank account. Stripe takes a few business days to confirm bank payments; you''ll both see it here when it does.');
    return 'processing';
  end if;
  -- 48 hours from the start of move-in day (so until 11:59 PM the day after), or from now if they paid after that
  ends := greatest((s.start_date::timestamp at time zone 'America/New_York'), now()) + interval '48 hours' - interval '1 minute';
  update public.deposits set status = 'held', payment_intent = coalesce(p_intent, payment_intent), paid_at = now(), window_ends_at = ends, updated_at = now() where id = p_id;
  perform public.sublease_log(s.id, 'rhedr', 'Deposit paid and held by Stripe', public.sublease_money(d.amount) || ' · problems can be reported until ' || to_char(ends at time zone 'America/New_York', 'Mon DD, YYYY HH12:MI AM') || ' ET');
  perform public.sublease_note(s.id, s.student_legal_name || ' paid the ' || public.sublease_money(d.amount) || ' deposit through Rhedr. Stripe holds it in '
    || s.poster_legal_name || '''s Stripe account until ' || to_char(ends at time zone 'America/New_York', 'FMDay, FMMonth FMDD at FMHH12:MI AM') || ' ET (48 hours after move-in starts). '
    || 'If there''s a problem moving in, ' || s.student_legal_name || ' can report it in "Sublease" before then. If not, it''s paid out to '
    || s.poster_legal_name || ' automatically.');
  return 'held';
end $$;

create or replace function public.deposit_unpaid(p_id bigint, p_session text, p_failed boolean) returns text
language plpgsql security definer set search_path = public as $$
declare d public.deposits; s public.subleases;
begin
  select * into d from public.deposits where id = p_id and checkout_session = p_session for update;
  if not found then return 'no such deposit'; end if;
  if d.status not in ('paying','processing') then return 'already ' || d.status; end if;
  update public.deposits set status = case when p_failed then 'failed' else 'canceled' end, updated_at = now() where id = p_id;
  if p_failed then
    select * into s from public.subleases where id = d.sublease_id;
    perform public.sublease_log(s.id, 'rhedr', 'Deposit payment failed');
    perform public.sublease_note(s.id, 'The ' || public.sublease_money(d.amount) || ' deposit payment didn''t go through (the bank or card declined it). '
      || s.student_legal_name || ' can try again in "Sublease".');
  end if;
  return case when p_failed then 'failed' else 'canceled' end;
end $$;

-- Stripe made the refund or the payout. p_kind: 'refund' or 'payout'.
create or replace function public.deposit_done(p_id bigint, p_kind text, p_ref text) returns text
language plpgsql security definer set search_path = public as $$
declare d public.deposits; s public.subleases; out_amt int;
begin
  select * into d from public.deposits where id = p_id for update;
  if not found then return 'no such deposit'; end if;
  select * into s from public.subleases where id = d.sublease_id;
  out_amt := d.amount - coalesce(d.refund_amount, 0);
  if p_kind = 'refund' and d.refund_id is null then
    update public.deposits set refund_id = p_ref, refunded_at = now(), last_error = null, error_at = null, tries = 0,
           status = case when d.decision = 'refund' then 'refunded' else status end, updated_at = now() where id = p_id;
    perform public.sublease_log(s.id, 'rhedr', 'Deposit refund made by Stripe', public.sublease_money(d.refund_amount) || ' · ' || p_ref);
    perform public.sublease_note(s.id, 'Stripe refunded ' || public.sublease_money(d.refund_amount) || ' of the deposit to ' || s.student_legal_name
      || '. It takes 5 to 10 business days to show up on the card or bank account it was paid from.');
  elsif p_kind = 'payout' and d.payout_id is null then
    update public.deposits set payout_id = p_ref, paid_out_at = now(), last_error = null, error_at = null, tries = 0,
           status = case when d.decision = 'split' then 'split' else 'released' end, updated_at = now() where id = p_id;
    perform public.sublease_log(s.id, 'rhedr', 'Deposit paid out by Stripe', public.sublease_money(out_amt) || ' · ' || p_ref);
    perform public.sublease_note(s.id, 'Stripe paid ' || public.sublease_money(out_amt) || ' of the deposit out to ' || s.poster_legal_name
      || '''s bank account (it usually arrives in 2 business days). From here it''s the security deposit in section 6 of the sublease.');
  end if;
  return (select status from public.deposits where id = p_id);
end $$;

create or replace function public.deposit_error(p_id bigint, p_error text) returns void
language sql security definer set search_path = public as $$
  update public.deposits set last_error = left(p_error, 500), error_at = now(), tries = tries + 1, updated_at = now() where id = p_id $$;

create or replace function public.deposit_disputed(p_intent text) returns bigint
language plpgsql security definer set search_path = public as $$
declare did bigint;
begin
  update public.deposits set disputed_at = coalesce(disputed_at, now()), updated_at = now() where payment_intent = p_intent returning id into did;
  if did is not null then perform public.sublease_log((select sublease_id from public.deposits where id = did), 'rhedr', 'The subtenant''s bank opened a chargeback on the deposit'); end if;
  return did;
end $$;

-- Every hour: deposits whose 48 hours passed with no problem reported go out to the poster, checkout pages left
-- open for a day are dropped, and payouts or refunds Stripe didn't take yet are tried again. Returns those to do.
create or replace function public.deposits_tick() returns setof bigint
language plpgsql security definer set search_path = public as $$
declare d record;
begin
  for d in select x.*, s.poster_legal_name, s.student_legal_name from public.deposits x join public.subleases s on s.id = x.sublease_id
            where x.status = 'held' and x.window_ends_at < now() for update of x loop
    update public.deposits set status = 'releasing', decision = 'release', decided_at = now(), decided_by = 'auto', updated_at = now() where id = d.id;
    perform public.sublease_log(d.sublease_id, 'rhedr', 'No move-in problem reported in 48 hours: deposit released');
    perform public.sublease_note(d.sublease_id, 'No problem was reported in the 48 hours after move-in, so Rhedr is asking Stripe to pay the '
      || public.sublease_money(d.amount) || ' deposit out to ' || d.poster_legal_name || '. It usually reaches their bank in 2 business days. '
      || d.poster_legal_name || ' now holds it as the security deposit in section 6 of the sublease.');
  end loop;
  update public.deposits set status = 'canceled', updated_at = now() where status = 'paying' and created_at < now() - interval '26 hours';
  return query select id from public.deposits
                where status in ('releasing','refunding') and (error_at is null or error_at < now() - interval '50 minutes')
                order by id limit 50;
end $$;

-- F. Who can call what ------------------------------------------------------------------------------------
revoke all on function public.deposits_mode(), public.deposit_offered(public.subleases), public.deposit_kick(jsonb),
  public.deposit_pack(bigint, bigint), public.deposit_account_set(uuid, text, text, boolean, bigint), public.deposit_session_set(bigint, text, text),
  public.deposit_paid(bigint, text, text, boolean), public.deposit_unpaid(bigint, text, boolean), public.deposit_done(bigint, text, text),
  public.deposit_error(bigint, text), public.deposit_disputed(text), public.deposits_tick() from public, anon, authenticated;
revoke all on function public.my_deposit(bigint), public.deposit_poster_terms(bigint, boolean), public.deposit_start(bigint, boolean),
  public.deposit_ok(bigint), public.deposit_claim(bigint, text, text), public.deposit_admin_list(), public.deposit_decide(bigint, text, int, text),
  public.deposit_set_mode(text) from public, anon;
grant execute on function public.my_deposit(bigint), public.deposit_poster_terms(bigint, boolean), public.deposit_start(bigint, boolean),
  public.deposit_ok(bigint), public.deposit_claim(bigint, text, text), public.deposit_admin_list(), public.deposit_decide(bigint, text, int, text),
  public.deposit_set_mode(text) to authenticated;
grant execute on function public.deposits_mode(), public.deposit_pack(bigint, bigint), public.deposit_account_set(uuid, text, text, boolean, bigint),
  public.deposit_session_set(bigint, text, text), public.deposit_paid(bigint, text, text, boolean), public.deposit_unpaid(bigint, text, boolean),
  public.deposit_done(bigint, text, text), public.deposit_error(bigint, text), public.deposit_disputed(text), public.deposits_tick() to service_role;
grant select on public.subleases to service_role;

-- G. Every hour: release deposits whose 48 hours passed, and retry payouts and refunds --------------------------
select cron.unschedule(jobid) from cron.job where jobname = 'deposits';
select cron.schedule('deposits', '47 * * * *', $job$
  select net.http_post(
    url := 'https://jszujotoetfhywyshxjq.supabase.co/functions/v1/deposits',
    headers := jsonb_build_object('Content-Type', 'application/json',
                                  'x-rhedr-job', (select secret from public.alert_job where id = 1)),
    body := '{}'::jsonb,
    timeout_milliseconds := 120000)
$job$);

-- Z. Same tidy-up as the end of the other files: no TRUNCATE/TRIGGER/REFERENCES for visitors, fixed search_path.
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
