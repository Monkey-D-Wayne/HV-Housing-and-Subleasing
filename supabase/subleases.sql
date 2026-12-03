-- Rhedr: sign the sublease on Rhedr, and ask the landlord to approve it (moat plan step 4).
-- Run setup.sql and messaging.sql first (both already ran on the live site). Then paste this whole file into
-- Supabase, SQL Editor, New query, and press Run. Running it again is safe.
--
-- How it works
--   1. Both students tap "We agreed on Rhedr" in their chat. Rhedr makes a sublease filled in from the listing
--      (address, unit, dates, rent, utilities, furnished) and from the chat (the subleases Edge Function reads
--      the chat and fills in a different rent, deposit or dates the two settled on).
--   2. The poster (the Sublessor) checks the details and adds the landlord's name and email. Each student types
--      their full legal name.
--   3. Both sign: typed name + "I agree" box. Rhedr records the time, internet address (IP) and device, and the
--      fingerprint (SHA-256) of the exact text they signed. Any change to the details clears the signatures.
--   4. Once both signed, each sees the other's psu.edu email (conversations.contact_shared_at), and the
--      subleases Edge Function makes the signed PDF, keeps a copy in the private "subleases" storage folder,
--      emails it to both students, and emails the landlord a link to approve or decline (rhedr.com/landlord).
--   5. The landlord's answer shows in the chat, and both students get the final PDF.
--
-- The template is marked "pending lawyer review" until site_settings.sublease_template_reviewed is turned on
-- (only after a lawyer has reviewed sublease_text below).
-- Step 5 (deposit protection through Stripe, a licensed payment company) lives in deposits.sql: it starts once
-- status = 'approved', and never changes the signed text.

-- A. Tables -----------------------------------------------------------------------------------------
create table if not exists public.subleases (
  id                   bigint generated always as identity primary key,
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now(),
  conversation_id      bigint unique references public.conversations(id) on delete set null,
  sublet_id            bigint references public.sublets(id) on delete set null,
  poster_id            uuid references auth.users(id) on delete set null,   -- the Sublessor (posted the sublet)
  student_id           uuid references auth.users(id) on delete set null,   -- the Subtenant
  -- draft: being filled in or signed. signed: both signed, waiting for the landlord. approved / declined: the
  -- landlord answered. void: cancelled by Rhedr (admin).
  status               text not null default 'draft' check (status in ('draft','signed','approved','declined','void')),
  template             text not null,                      -- which version of the template text
  template_reviewed    boolean not null default false,     -- false: the text says "pending lawyer review"
  -- the details that go into the text
  poster_legal_name    text check (char_length(poster_legal_name) between 3 and 80),
  student_legal_name   text check (char_length(student_legal_name) between 3 and 80),
  space                text check (space in ('room','unit')),
  address              text check (char_length(address) between 3 and 160),
  unit                 text check (char_length(unit) <= 40),
  start_date           date,
  end_date             date,
  rent                 int check (rent between 50 and 6000),
  rent_due_day         int not null default 1 check (rent_due_day between 1 and 28),
  deposit              int check (deposit between 0 and 12000),
  utilities_included   boolean not null default false,
  utilities_note       text check (char_length(utilities_note) <= 300),
  furnished            boolean not null default false,
  landlord_name        text check (char_length(landlord_name) between 2 and 100),
  landlord_email       text check (landlord_email ~* '^[^@\s]+@[^@\s]+\.[a-z]{2,}$'),
  extra_terms          text check (char_length(extra_terms) <= 1500),
  filled_from_chat     text[] not null default '{}',       -- what Rhedr took from the chat (shown so they check it)
  details_saved_at     timestamptz,                        -- the poster saved the details at least once
  -- signatures (each side's own, of the text whose fingerprint is *_sig_hash)
  poster_signed_at     timestamptz,
  poster_sig_name      text,
  poster_sig_hash      text,
  poster_sig_ip        text,
  poster_sig_agent     text,
  student_signed_at    timestamptz,
  student_sig_name     text,
  student_sig_hash     text,
  student_sig_ip       text,
  student_sig_agent    text,
  signed_at            timestamptz,                        -- both signed
  signed_hash          text,
  -- the landlord
  landlord_status      text not null default 'not_sent' check (landlord_status in ('not_sent','pending','approved','declined')),
  landlord_sent_at     timestamptz,
  landlord_sends       int not null default 0,
  landlord_reminded_at timestamptz,
  landlord_decided_at  timestamptz,
  landlord_decider     text,                               -- the name typed by whoever answered the link
  landlord_note        text,
  landlord_ip          text,
  -- the copies (PDF in the private storage folder "subleases")
  pdf_path             text,                               -- the parties' copy (<id>/...)
  pdf_made_at          timestamptz,
  signed_emailed_at    timestamptz,                        -- both students got the signed PDF
  decision_emailed_at  timestamptz,                        -- both students got the landlord's answer
  -- Kept for compatibility, always 'off_rhedr'. Deposits paid through Rhedr (Stripe) are tracked in public.deposits
  -- (deposits.sql) instead. The note below was the original plan.
  -- When payments through a licensed partner exist, add values like 'requested', 'held', 'released', 'refunded'
  -- here, only offer them once status = 'approved', and add the payment terms to sublease_text as a new
  -- template version (never change what an already signed sublease says).
  payment_status       text not null default 'off_rhedr' check (payment_status in ('off_rhedr')),
  check (end_date is null or start_date is null or end_date > start_date)
);
create index if not exists subleases_poster on public.subleases (poster_id);
create index if not exists subleases_student on public.subleases (student_id);

-- The landlord's private link. Kept apart so the students can never see it (and approve their own sublease).
create table if not exists public.sublease_tokens (
  sublease_id bigint primary key references public.subleases(id) on delete cascade,
  token       uuid not null unique default gen_random_uuid(),
  email       text not null,
  created_at  timestamptz not null default now()
);

-- Everything that happened, with time, IP and device: the audit trail printed on the PDF.
create table if not exists public.sublease_events (
  id          bigint generated always as identity primary key,
  sublease_id bigint not null references public.subleases(id) on delete cascade,
  at          timestamptz not null default now(),
  actor       text not null check (actor in ('poster','student','landlord','rhedr','admin')),
  event       text not null,
  detail      text,
  ip          text,
  agent       text
);
create index if not exists sublease_events_s on public.sublease_events (sublease_id, id);

alter table public.subleases add column if not exists record_path text;
-- Rhedr checks the landlord's email before the landlord gets the link (rhedr.com/admin, Subleases). Subleases
-- already sent to a landlord before this check existed count as checked (only the first time this runs).
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'subleases' and column_name = 'landlord_ok_at') then
    alter table public.subleases add column landlord_ok_at timestamptz;
    update public.subleases set landlord_ok_at = coalesce(landlord_sent_at, signed_at) where signed_at is not null;
  end if;
end $$;
-- A landlord email at a free email service (or a student email) is a reason to look closer before sending
create or replace function public.sublease_free_mail(e text) returns boolean
language sql immutable set search_path = public as $$
  select coalesce(lower(split_part(e, '@', 2)) ~ ('^(gmail|googlemail|yahoo|ymail|rocketmail|hotmail|outlook|live|msn|aol|icloud|me|mac|'
    || 'proton|protonmail|pm|gmx|mail|yandex|zoho|tutanota|fastmail|hey|duck|inbox|comcast|verizon|att|sbcglobal|psu)\.'), false) $$;   -- Rhedr's record copy (records/<id>/...), admins only
alter table public.site_settings add column if not exists sublease_template_reviewed boolean not null default false;

alter table public.subleases enable row level security;        -- no policies: everything goes through the functions below
alter table public.sublease_tokens enable row level security;
alter table public.sublease_events enable row level security;
revoke all on public.subleases, public.sublease_tokens, public.sublease_events from anon, authenticated;

-- B. Helpers ------------------------------------------------------------------------------------------
-- Who's asking: the IP and device of the request, as Supabase passes them on.
-- The IP comes only from Cloudflare's header (Cloudflare sets it, the visitor can't). Headers like X-Forwarded-For
-- can be typed in by the visitor, so they're never used: without Cloudflare's header the IP is "not recorded".
create or replace function public.req_header(h text) returns text
language sql stable as $$ select (nullif(current_setting('request.headers', true), '')::json) ->> h $$;
create or replace function public.req_ip() returns text
language sql stable as $$
  select left(nullif(trim(public.req_header('cf-connecting-ip')), ''), 64) $$;
create or replace function public.req_agent() returns text
language sql stable as $$ select left(public.req_header('user-agent'), 300) $$;

create or replace function public.sublease_log(p_id bigint, p_actor text, p_event text, p_detail text default null) returns void
language sql security definer set search_path = public as $$
  insert into public.sublease_events (sublease_id, actor, event, detail, ip, agent)
  values (p_id, p_actor, p_event, left(p_detail, 500), public.req_ip(), public.req_agent()) $$;

-- A note from Rhedr in the chat (it also makes the "new message" email go out, so it doubles as the notification)
create or replace function public.sublease_note(p_id bigint, p_body text) returns void
language plpgsql security definer set search_path = public as $$
declare cid bigint := (select conversation_id from public.subleases where id = p_id);
begin
  if cid is not null then insert into public.messages (conversation_id, sender_id, body) values (cid, null, left(p_body, 2000)); end if;
end $$;

create or replace function public.sublease_money(n int) returns text
language sql immutable as $$ select '$' || to_char(n, 'FM999,990') $$;
create or replace function public.sublease_day(d date) returns text
language sql immutable as $$ select to_char(d, 'FMMonth FMDD, YYYY') $$;
create or replace function public.sublease_nth(n int) returns text
language sql immutable as $$
  select n || case when n % 100 between 11 and 13 then 'th' when n % 10 = 1 then 'st' when n % 10 = 2 then 'nd' when n % 10 = 3 then 'rd' else 'th' end $$;
-- one line of typed text, no markup at the start (# and ! mean headings and notices in the text below)
create or replace function public.sublease_clean(t text) returns text
language sql immutable as $$ select nullif(trim(regexp_replace(regexp_replace(coalesce(t, ''), '\s+', ' ', 'g'), '^[#!\s-]+', '')), '') $$;
create or replace function public.sublease_name_key(t text) returns text
language sql immutable as $$ select lower(regexp_replace(trim(coalesce(t, '')), '\s+', ' ', 'g')) $$;
-- landlord@example.com shown as l•••@example.com to the student until both signed
create or replace function public.sublease_hide_email(e text) returns text
language sql immutable as $$ select case when e is null then null else left(e, 1) || '•••@' || split_part(e, '@', 2) end $$;

-- What's still missing before anyone can sign
create or replace function public.sublease_missing(s public.subleases) returns text[]
language sql stable as $$
  select array_remove(array[
    case when s.poster_legal_name is null then 'the poster''s full legal name' end,
    case when s.student_legal_name is null then 'the subtenant''s full legal name' end,
    case when s.address is null then 'the address' end,
    case when s.start_date is null or s.end_date is null then 'the dates' end,
    case when s.rent is null then 'the monthly rent' end,
    case when s.deposit is null then 'the deposit (0 if none)' end,
    case when s.landlord_name is null then 'the landlord''s name' end,
    case when s.landlord_email is null then 'the landlord''s email' end,
    case when s.details_saved_at is null then 'the poster checking the details' end
  ], null) $$;

-- C. The agreement text ------------------------------------------------------------------------------------
-- The ONE place the sublease's words live. The Sublets page, the landlord page and the PDF all show this text,
-- and each signature records the SHA-256 of exactly this text. Lines starting "# " are the title, "## " headings,
-- "! " a highlighted notice; other lines are paragraphs.
-- To change the wording: get it reviewed, bump the template name in sublease_create, and keep the old wording
-- for subleases that already use the old template (signed ones must never change).
-- Not reviewed by a lawyer yet (Nov 28 2026). Boaz is having it reviewed (likely Penn State Law's clinic).
create or replace function public.sublease_text(s public.subleases) returns text
language plpgsql stable set search_path = public as $$
declare
  pn text := coalesce(s.poster_legal_name, '[Sublessor''s full legal name]');
  sn text := coalesce(s.student_legal_name, '[Subtenant''s full legal name]');
  place text := coalesce(s.address, '[address]') || coalesce(', Unit ' || public.sublease_clean(s.unit), '');
  sd text := coalesce(public.sublease_day(s.start_date), '[start date]');
  ed text := coalesce(public.sublease_day(s.end_date), '[end date]');
  rent text := coalesce(public.sublease_money(s.rent), '[monthly rent]');
  ll text := coalesce(s.landlord_name, '[landlord or property manager]');
  t text;
begin
  t := '# Sublease Agreement' || E'\n';
  if not s.template_reviewed then
    t := t || '! DRAFT TEMPLATE, PENDING LAWYER REVIEW. Rhedr''s sublease template has not been reviewed by a lawyer yet. '
           || 'It is offered as a convenience and is not legal advice. Read it carefully before signing, and ask a lawyer if you are unsure about anything in it.' || E'\n';
  end if;
  t := t || 'Rhedr agreement R-' || s.id || ' · Template ' || s.template || E'\n'
    || '## 1. The parties' || E'\n'
    || 'This sublease agreement (the "Agreement") is between ' || pn || ' (the "Sublessor"), who rents the place below from the Landlord, and '
    || sn || ' (the "Subtenant"). Each of them confirms they are at least 18 years old.' || E'\n'
    || '## 2. The place' || E'\n'
    || case when s.space = 'unit' then 'The whole unit at ' else 'A private bedroom at, and shared use of the common areas of, ' end
    || place || ' (the "Premises"). The Premises are ' || case when s.furnished then 'furnished' else 'unfurnished' end
    || ', as they were when the Subtenant last saw them or as shown in the Rhedr listing.' || E'\n'
    || '## 3. The master lease and the landlord''s consent' || E'\n'
    || 'The Sublessor rents the Premises from ' || ll || ' (the "Landlord") under a lease (the "Master Lease"). '
    || 'This Agreement takes effect only once the Landlord consents to it in writing. Consent given through Rhedr''s approval link counts as written consent. '
    || 'If the Landlord declines, or has not consented by the Start Date, this Agreement is cancelled, the Subtenant does not move in, '
    || 'and the Sublessor returns any money the Subtenant paid under it within 10 days.' || E'\n'
    || 'Before the Start Date, the Sublessor gives the Subtenant a copy of the Master Lease (the Sublessor may black out their own financial and personal details). '
    || 'During the Term, the Subtenant follows the Master Lease''s rules for the Premises as if they were the tenant, except for paying the Landlord. '
    || 'If this Agreement and the Master Lease disagree, the Master Lease controls as between the Landlord and either party.' || E'\n'
    || '## 4. The term' || E'\n'
    || 'The sublease starts on ' || sd || ' (the "Start Date") and ends on ' || ed || ' (the "End Date"); together, the "Term". '
    || 'The Subtenant moves out and returns all keys by 11:59 p.m. on the End Date. There is no right to stay longer or to renew '
    || 'unless both parties, and the Landlord where the Master Lease requires it, agree in writing.' || E'\n'
    || '## 5. Rent' || E'\n'
    || 'The Subtenant pays the Sublessor ' || rent || ' per month, due on the ' || public.sublease_nth(s.rent_due_day) || ' day of each month. '
    || 'The first payment is due on or before the Start Date. For a month the Term only partly covers, rent is the monthly rent divided by the number '
    || 'of days in that month, times the number of days of the Term in that month. Whoever receives a payment gives a written receipt on request '
    || '(a payment app record counts). The Sublessor stays responsible for paying the Landlord everything due under the Master Lease.' || E'\n'
    || '## 6. Security deposit' || E'\n'
    || case when coalesce(s.deposit, 1) = 0 then 'There is no security deposit.'
            else 'The Subtenant pays the Sublessor a security deposit of ' || coalesce(public.sublease_money(s.deposit), '[deposit]')
              || ' on or before the Start Date. Within 30 days after the End Date and the return of the keys, the Sublessor returns the deposit, '
              || 'minus only unpaid rent and the reasonable cost of repairing damage the Subtenant or their guests caused beyond normal wear and tear, '
              || 'together with a written list of any deductions.' end || E'\n'
    || '## 7. Utilities' || E'\n'
    || case when s.utilities_included then 'The rent includes utilities.' else 'The rent does not include utilities.' end
    || coalesce(' Details: ' || public.sublease_clean(s.utilities_note), '') || E'\n'
    || '## 8. Move-in condition and care of the Premises' || E'\n'
    || 'Within 3 days after the Start Date, the Subtenant may send the Sublessor written notes and photos of any damage already there; '
    || 'the Subtenant is not charged for those items. The Subtenant keeps the Premises clean and in the same condition, except for normal wear and tear, '
    || 'and reports needed repairs promptly. The Sublessor passes repair requests on to the Landlord.' || E'\n'
    || '## 9. Use of the Premises' || E'\n'
    || 'The Subtenant uses the Premises only as a home, follows the law and the building''s rules, and does not sublet again, assign this Agreement, '
    || 'add occupants or keep pets without the Sublessor''s written okay (and the Landlord''s, where the Master Lease requires it).' || E'\n'
    || '## 10. Keys and access' || E'\n'
    || 'The Sublessor provides keys and any access cards on or before the Start Date, once the Landlord has consented. '
    || 'The Landlord may enter the Premises as the Master Lease allows.' || E'\n'
    || '## 11. The Sublessor''s promises' || E'\n'
    || 'The Sublessor promises that the Master Lease is in effect and runs at least through the End Date, that they are not behind on rent to the Landlord, '
    || 'and that they will promptly pass on to the Subtenant any notice from the Landlord about the Premises. If the Master Lease ends early for a reason '
    || 'that is not the Subtenant''s fault, the Sublessor refunds the rent paid for days after it ends, and the deposit as in section 6.' || E'\n'
    || '## 12. Ending early' || E'\n'
    || 'This Agreement can end early only by a written agreement signed by both parties (and approved by the Landlord where the Master Lease requires it), '
    || 'or as the Master Lease or the law allows.' || E'\n'
    || '## 13. Responsibility and insurance' || E'\n'
    || 'Each party is responsible for their own actions and their guests'' actions. The Subtenant is encouraged to get renter''s insurance; '
    || 'the Sublessor''s and the Landlord''s insurance may not cover the Subtenant''s belongings.' || E'\n'
    || '## 14. Additional terms' || E'\n'
    || coalesce(nullif(btrim(regexp_replace(regexp_replace(replace(coalesce(s.extra_terms, ''), E'\r', ''), '(^|\n)[#!\s]+', '\1', 'g'), '\n{2,}', E'\n', 'g'), E' \n\t'), ''), 'None.') || E'\n'
    || '## 15. General' || E'\n'
    || 'This Agreement, together with the Master Lease where it applies, is the whole agreement between the parties about the sublease. '
    || 'Changes must be in writing and signed by both parties. Pennsylvania law governs this Agreement. If any part of it cannot be enforced, the rest still applies.' || E'\n'
    || '## 16. Signing electronically' || E'\n'
    || 'The parties agree to sign this Agreement electronically. Typing their full name and checking the consent box on Rhedr has the same effect as a handwritten signature. '
    || 'Rhedr records the date, time, internet address and device of each signature, and emails each party a signed copy.' || E'\n'
    || '## 17. Rhedr''s role' || E'\n'
    || 'Rhedr (rhedr.com) provides this form and records the signatures and the Landlord''s answer. Rhedr is not a party to this Agreement, '
    || 'is not a landlord, agent or broker, does not inspect the Premises or check the Master Lease, and does not hold rent or deposits. '
    || 'The parties pay each other directly.' || E'\n'
    || '## Signatures' || E'\n'
    || 'Sublessor: ' || pn || E'\n'
    || 'Subtenant: ' || sn;
  return t;
end $$;

create or replace function public.sublease_hash(s public.subleases) returns text
language sql stable set search_path = public as $$
  select encode(extensions.digest(convert_to(public.sublease_text(s), 'UTF8'), 'sha256'), 'hex') $$;

-- D. Making the sublease ---------------------------------------------------------------------------------
-- Called by agree_deal (messaging.sql) when both tapped "We agreed on Rhedr". Also sublease_start below, for
-- chats that were agreed before signing existed. Returns the sublease's id.
create or replace function public.sublease_create(p_conv bigint) returns bigint
language plpgsql security definer set search_path = public as $$
declare c public.conversations; l public.sublets; sid bigint; addr text;
begin
  select id into sid from public.subleases where conversation_id = p_conv;
  if sid is not null then return sid; end if;
  select * into c from public.conversations where id = p_conv;
  if not found or c.agreed_at is null then raise exception 'Tap "We agreed on Rhedr" together first'; end if;
  select * into l from public.sublets where id = c.sublet_id;
  addr := public.sublease_clean(l.address);
  if addr is not null and addr !~* '(state college|\ypa\y|pennsylvania|\d{5})' then addr := addr || ', State College, PA'; end if;
  insert into public.subleases (conversation_id, sublet_id, poster_id, student_id, template, template_reviewed,
                                space, address, unit, start_date, end_date, rent, utilities_included, furnished)
  values (c.id, c.sublet_id, c.poster_id, c.student_id, 'R1 (Nov 2026)',
          coalesce((select sublease_template_reviewed from public.site_settings where id = 1), false),
          coalesce(l.space, 'room'), left(addr, 160), left(public.sublease_clean(l.unit), 40),
          l.start_date, l.end_date, l.price, coalesce(l.utilities, false), coalesce(l.furnished, false))
  returning id into sid;
  perform public.sublease_log(sid, 'rhedr', 'Sublease made from the listing');
  update public.conversations set deal_status = 'draft' where id = p_conv;
  perform public.sublease_note(sid, 'You both agreed on Rhedr, so Rhedr made your sublease from the listing. Next: '
    || coalesce(nullif(trim(l.contact_name), ''), 'The poster') || ' checks the details and adds the landlord, you both type your full name, and you both sign. '
    || 'Tap "Sublease" at the top of this chat.'
    || case when c.contact_shared_at is null then ' You''ll see each other''s psu.edu email once you both sign.' else '' end);
  -- the subleases Edge Function reads the chat for a rent, deposit or dates the two settled on
  begin
    perform net.http_post(
      url := 'https://jszujotoetfhywyshxjq.supabase.co/functions/v1/subleases',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-rhedr-job', (select secret from public.alert_job where id = 1)),
      body := jsonb_build_object('prefill', sid),
      timeout_milliseconds := 30000);
  exception when others then null;   -- never let it get in the way
  end;
  return sid;
end $$;
revoke all on function public.sublease_create(bigint) from public, anon, authenticated;

create or replace function public.sublease_start(p_conv bigint) returns bigint
language plpgsql security definer set search_path = public as $$
begin
  if not public.in_chat(p_conv) then raise exception 'That chat no longer exists'; end if;
  return public.sublease_create(p_conv);
end $$;

-- Everything the Sublets page shows about the sublease in one chat (null if there is none yet)
create or replace function public.my_sublease(p_conv bigint) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.subleases; me uuid := auth.uid(); poster boolean; signed boolean;
begin
  select * into s from public.subleases where conversation_id = p_conv;
  if not found or me is null or me not in (s.poster_id, s.student_id) then return null; end if;
  poster := me = s.poster_id;
  signed := s.signed_at is not null;
  return jsonb_build_object(
    'id', s.id, 'status', s.status, 'i_am', case when poster then 'poster' else 'student' end,
    'template', s.template, 'template_reviewed', s.template_reviewed,
    'poster_legal_name', s.poster_legal_name, 'student_legal_name', s.student_legal_name,
    'space', s.space, 'address', s.address, 'unit', s.unit, 'start_date', s.start_date, 'end_date', s.end_date,
    'rent', s.rent, 'rent_due_day', s.rent_due_day, 'deposit', s.deposit, 'utilities_included', s.utilities_included,
    'utilities_note', s.utilities_note, 'furnished', s.furnished, 'landlord_name', s.landlord_name,
    'landlord_email', case when poster or signed then s.landlord_email else public.sublease_hide_email(s.landlord_email) end,
    'extra_terms', s.extra_terms, 'filled_from_chat', to_jsonb(s.filled_from_chat), 'details_saved_at', s.details_saved_at,
    'poster_signed_at', s.poster_signed_at, 'poster_sig_name', s.poster_sig_name,
    'student_signed_at', s.student_signed_at, 'student_sig_name', s.student_sig_name,
    'signed_at', s.signed_at, 'landlord_status', s.landlord_status, 'landlord_sent_at', s.landlord_sent_at,
    'landlord_decided_at', s.landlord_decided_at, 'landlord_decider', s.landlord_decider, 'landlord_note', s.landlord_note,
    'pdf_path', s.pdf_path, 'pdf_made_at', s.pdf_made_at, 'payment_status', s.payment_status,
    'landlord_ok_at', s.landlord_ok_at, 'landlord_free_mail', public.sublease_free_mail(s.landlord_email),
    'missing', to_jsonb(public.sublease_missing(s)),
    'text', public.sublease_text(s), 'hash', public.sublease_hash(s));
end $$;

-- What a signature covers: the text, plus the landlord's email (it isn't in the text, but it decides who gets to
-- approve the sublease, so changing it after someone signed clears the signatures too)
create or replace function public.sublease_sig_key(s public.subleases) returns text
language sql stable set search_path = public as $$ select public.sublease_hash(s) || '|' || coalesce(lower(s.landlord_email), '') $$;

-- Clears both signatures when what they'd sign changed (called after every change below)
create or replace function public.sublease_changed(p_id bigint, p_before text, p_who text) returns void
language plpgsql security definer set search_path = public as $$
declare s public.subleases;
begin
  select * into s from public.subleases where id = p_id;
  if public.sublease_sig_key(s) = p_before then return; end if;
  update public.subleases set updated_at = now() where id = p_id;
  if s.poster_signed_at is not null or s.student_signed_at is not null then
    update public.subleases set poster_signed_at = null, poster_sig_name = null, poster_sig_hash = null, poster_sig_ip = null, poster_sig_agent = null,
           student_signed_at = null, student_sig_name = null, student_sig_hash = null, student_sig_ip = null, student_sig_agent = null
     where id = p_id;
    perform public.sublease_log(p_id, 'rhedr', 'Signatures cleared because the details changed');
    perform public.sublease_note(p_id, p_who || ' changed the sublease, so the signatures were cleared. Please read it again and sign.');
  end if;
end $$;

-- The poster saves the details. p: {poster_legal_name, address, unit, space, start_date, end_date, rent, rent_due_day,
-- deposit, utilities_included, utilities_note, furnished, landlord_name, landlord_email, extra_terms}
create or replace function public.sublease_save(p_id bigint, p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.subleases; me uuid := auth.uid(); before text; em text; first_time boolean;
begin
  select * into s from public.subleases where id = p_id for update;
  if not found or me is distinct from s.poster_id then raise exception 'Only the student who posted the sublet can change these details'; end if;
  if s.status <> 'draft' then raise exception 'This sublease is already signed, so it can''t change. To change it, make a new agreement with the other student and the landlord.'; end if;
  if (select closed_at from public.conversations where id = s.conversation_id) is not null then raise exception 'This chat is closed'; end if;
  before := public.sublease_sig_key(s);
  first_time := s.details_saved_at is null;
  p := to_jsonb(s) || coalesce(p, '{}'::jsonb);   -- anything not sent stays as it is
  em := lower(public.sublease_clean(p ->> 'landlord_email'));
  if public.sublease_clean(p ->> 'poster_legal_name') is not null and public.sublease_clean(p ->> 'poster_legal_name') !~ '\S+\s+\S+' then
    raise exception 'Type your full legal name (first and last), as on your ID'; end if;
  if nullif(p ->> 'rent', '') is not null and (p ->> 'rent')::numeric not between 50 and 6000 then raise exception 'Rent has to be between $50 and $6,000 a month'; end if;
  if nullif(p ->> 'deposit', '') is not null and (p ->> 'deposit')::numeric not between 0 and 12000 then raise exception 'The deposit has to be between $0 and $12,000'; end if;
  if nullif(p ->> 'rent_due_day', '') is not null and (p ->> 'rent_due_day')::numeric not between 1 and 28 then raise exception 'Rent due day has to be between 1 and 28'; end if;
  if char_length(public.sublease_clean(p ->> 'address')) < 3 then raise exception 'Add the full address'; end if;
  if char_length(trim(coalesce(p ->> 'extra_terms', ''))) > 1500 then raise exception 'Additional terms can be up to 1,500 characters'; end if;
  if em is not null then
    if em !~ '^[^@\s]+@[^@\s]+\.[a-z]{2,}$' then raise exception 'That landlord email doesn''t look right'; end if;
    if em in (select lower(email) from auth.users where id in (s.poster_id, s.student_id)) then
      raise exception 'Use the landlord''s or property manager''s email, not yours or the other student''s'; end if;
    if em ~ '@(send\.)?rhedr\.com$' then raise exception 'Use the landlord''s or property manager''s own email'; end if;
  end if;
  if (p ->> 'start_date') is not null and (p ->> 'end_date') is not null and (p ->> 'end_date')::date <= (p ->> 'start_date')::date then
    raise exception 'The end date has to be after the start date'; end if;
  update public.subleases set
    poster_legal_name  = left(public.sublease_clean(p ->> 'poster_legal_name'), 80),
    address            = left(public.sublease_clean(p ->> 'address'), 160),
    unit               = left(public.sublease_clean(p ->> 'unit'), 40),
    space              = case when p ->> 'space' in ('room','unit') then p ->> 'space' else s.space end,
    start_date         = nullif(p ->> 'start_date', '')::date,
    end_date           = nullif(p ->> 'end_date', '')::date,
    rent               = nullif(p ->> 'rent', '')::numeric::int,
    rent_due_day       = coalesce(nullif(p ->> 'rent_due_day', '')::int, 1),
    deposit            = nullif(p ->> 'deposit', '')::numeric::int,
    utilities_included = coalesce((p ->> 'utilities_included')::boolean, false),
    utilities_note     = left(public.mask_text(public.sublease_clean(p ->> 'utilities_note')), 300),
    furnished          = coalesce((p ->> 'furnished')::boolean, false),
    landlord_name      = left(public.sublease_clean(p ->> 'landlord_name'), 100),
    landlord_email     = em,
    -- typed terms could carry a phone number past the chat filter, so they get the same treatment as a listing
    extra_terms        = left(public.mask_text(nullif(trim(p ->> 'extra_terms'), '')), 1500),
    details_saved_at   = now()
  where id = p_id;
  perform public.sublease_log(p_id, 'poster', case when first_time then 'Details checked and saved' else 'Details changed' end);
  if first_time then
    perform public.sublease_note(p_id, coalesce((select poster_legal_name from public.subleases where id = p_id), 'The poster') || ' checked the sublease details. Open "Sublease" to read it, type your full name and sign.');
  end if;
  perform public.sublease_changed(p_id, before, coalesce((select poster_legal_name from public.subleases where id = p_id), 'The poster'));
  return public.my_sublease(s.conversation_id);
end $$;

-- Each student types their own full legal name (the poster can also do it in sublease_save)
create or replace function public.sublease_set_name(p_id bigint, p_name text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.subleases; me uuid := auth.uid(); nm text := left(public.sublease_clean(p_name), 80); before text;
begin
  select * into s from public.subleases where id = p_id for update;
  if not found or me is null or me not in (s.poster_id, s.student_id) then raise exception 'That sublease no longer exists'; end if;
  if s.status <> 'draft' then raise exception 'This sublease is already signed'; end if;
  if nm is null or char_length(nm) < 3 or nm !~ '\S+\s+\S+' then raise exception 'Type your full legal name (first and last), as on your ID'; end if;
  before := public.sublease_sig_key(s);
  if me = s.poster_id then update public.subleases set poster_legal_name = nm where id = p_id;
  else update public.subleases set student_legal_name = nm where id = p_id; end if;
  perform public.sublease_log(p_id, case when me = s.poster_id then 'poster' else 'student' end, 'Full name added', nm);
  perform public.sublease_changed(p_id, before, nm);
  return public.my_sublease(s.conversation_id);
end $$;

-- Sign. p_hash is the fingerprint of the text the student was shown, so nobody signs a version they didn't read.
create or replace function public.sublease_sign(p_id bigint, p_name text, p_hash text, p_consent boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.subleases; me uuid := auth.uid(); poster boolean; legal text; h text; nm text := left(public.sublease_clean(p_name), 80);
        missing text[];
begin
  select * into s from public.subleases where id = p_id for update;
  if not found or me is null or me not in (s.poster_id, s.student_id) then raise exception 'That sublease no longer exists'; end if;
  if s.status <> 'draft' then return public.my_sublease(s.conversation_id); end if;
  if (select closed_at from public.conversations where id = s.conversation_id) is not null then raise exception 'This chat is closed'; end if;
  missing := public.sublease_missing(s);
  if cardinality(missing) > 0 then raise exception 'Before signing, the sublease needs %', array_to_string(missing, ', '); end if;
  if not coalesce(p_consent, false) then raise exception 'Check the box to agree to sign electronically'; end if;
  h := public.sublease_hash(s);
  if p_hash is distinct from h then raise exception 'The sublease changed while you were reading it. Read the new version and sign again.'; end if;
  poster := me = s.poster_id;
  legal := case when poster then s.poster_legal_name else s.student_legal_name end;
  if public.sublease_name_key(nm) <> public.sublease_name_key(legal) then
    raise exception 'Type your name exactly as it appears in the sublease: %', legal; end if;
  if poster then
    if s.poster_signed_at is not null then return public.my_sublease(s.conversation_id); end if;
    update public.subleases set poster_signed_at = now(), poster_sig_name = nm, poster_sig_hash = h,
           poster_sig_ip = public.req_ip(), poster_sig_agent = public.req_agent() where id = p_id returning * into s;
  else
    if s.student_signed_at is not null then return public.my_sublease(s.conversation_id); end if;
    update public.subleases set student_signed_at = now(), student_sig_name = nm, student_sig_hash = h,
           student_sig_ip = public.req_ip(), student_sig_agent = public.req_agent() where id = p_id returning * into s;
  end if;
  perform public.sublease_log(p_id, case when poster then 'poster' else 'student' end, 'Signed', nm || ' · document SHA-256 ' || h);
  if s.poster_sig_hash = h and s.student_sig_hash = h then
    update public.subleases set status = 'signed', signed_at = now(), signed_hash = h,
           landlord_status = 'pending', landlord_sent_at = null, landlord_ok_at = null, landlord_sends = 0 where id = p_id returning * into s;
    insert into public.sublease_tokens (sublease_id, email) values (p_id, s.landlord_email)
    on conflict (sublease_id) do update set token = gen_random_uuid(), email = excluded.email, created_at = now();
    -- the anti-leak rule: emails are shown, and messages aren't masked any more, only once both signed
    update public.conversations set contact_shared_at = coalesce(contact_shared_at, now()), deal_status = 'signed' where id = s.conversation_id;
    perform public.sublease_log(p_id, 'rhedr', 'Both signed. Rhedr checks the landlord''s email before sending', s.landlord_email);
    perform public.sublease_note(p_id, 'You both signed the sublease. Your psu.edu emails are now shown at the top of this chat. '
      || 'Rhedr is emailing you each the signed PDF. Next, Rhedr checks the landlord''s email (usually within a day) and then asks '
      || s.landlord_name || ' to approve it. Don''t move in or hand over keys until the landlord approves.');
    begin   -- the subleases Edge Function makes the PDF and sends the emails (and tries again every hour if this fails)
      perform net.http_post(
        url := 'https://jszujotoetfhywyshxjq.supabase.co/functions/v1/subleases',
        headers := jsonb_build_object('Content-Type', 'application/json', 'x-rhedr-job', (select secret from public.alert_job where id = 1)),
        body := jsonb_build_object('signed', p_id),
        timeout_milliseconds := 60000);
    exception when others then null;
    end;
  else
    perform public.sublease_note(p_id, legal || ' signed the sublease. ' || case when poster then 'Open "Sublease" to read it and sign too.' else 'Waiting for the poster to sign.' end);
  end if;
  return public.my_sublease(s.conversation_id);
end $$;

-- The poster fixes the landlord's email (a typo, or the landlord asked to use another) and Rhedr sends a new link.
-- The old link stops working. A new email waits for Rhedr's check again; the same, already checked email goes
-- straight out. At most 5 tries, and one every 10 minutes.
create or replace function public.sublease_landlord_resend(p_id bigint, p_email text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.subleases; em text := lower(public.sublease_clean(p_email));
begin
  select * into s from public.subleases where id = p_id for update;
  if not found or auth.uid() is distinct from s.poster_id then raise exception 'Only the student who posted the sublet can do this'; end if;
  if s.status <> 'signed' or s.landlord_status <> 'pending' then raise exception 'The landlord has already answered'; end if;
  if em is null or em !~ '^[^@\s]+@[^@\s]+\.[a-z]{2,}$' then raise exception 'That landlord email doesn''t look right'; end if;
  if em in (select lower(email) from auth.users where id in (s.poster_id, s.student_id)) or em ~ '@(send\.)?rhedr\.com$' then
    raise exception 'Use the landlord''s or property manager''s email, not yours or the other student''s'; end if;
  if (select count(*) from public.sublease_events where sublease_id = p_id and event like 'Landlord email %by the poster') >= 5 then
    raise exception 'That''s 5 tries already. Write to support@rhedr.com and we''ll help.'; end if;
  if exists (select 1 from public.sublease_events where sublease_id = p_id and event like 'Landlord email %by the poster' and at > now() - interval '10 minutes') then
    raise exception 'You just did that. Try again in a few minutes.'; end if;
  update public.sublease_tokens set token = gen_random_uuid(), email = em, created_at = now() where sublease_id = p_id;
  if em is distinct from s.landlord_email or s.landlord_ok_at is null then
    -- a new email: Rhedr checks it first (the old link already stopped working)
    update public.subleases set landlord_email = em, landlord_ok_at = null, landlord_sent_at = null, landlord_reminded_at = null, updated_at = now() where id = p_id;
    perform public.sublease_log(p_id, 'poster', 'Landlord email changed by the poster', em);
    perform public.sublease_note(p_id, 'The landlord''s email was changed to ' || em || '. Rhedr checks it (usually within a day) and then sends the approval request.');
    begin
      perform net.http_post(
        url := 'https://jszujotoetfhywyshxjq.supabase.co/functions/v1/subleases',
        headers := jsonb_build_object('Content-Type', 'application/json', 'x-rhedr-job', (select secret from public.alert_job where id = 1)),
        body := jsonb_build_object('review', p_id),
        timeout_milliseconds := 60000);
    exception when others then null;
    end;
    return public.my_sublease(s.conversation_id);
  end if;
  update public.subleases set landlord_sent_at = now(), landlord_sends = landlord_sends + 1, landlord_reminded_at = null, updated_at = now() where id = p_id;
  perform public.sublease_log(p_id, 'poster', 'Landlord email sent again by the poster', em);
  perform public.sublease_note(p_id, 'Rhedr sent the landlord approval request again.');
  begin
    perform net.http_post(
      url := 'https://jszujotoetfhywyshxjq.supabase.co/functions/v1/subleases',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-rhedr-job', (select secret from public.alert_job where id = 1)),
      body := jsonb_build_object('send_landlord', p_id),
      timeout_milliseconds := 60000);
  exception when others then null;
  end;
  return public.my_sublease(s.conversation_id);
end $$;

-- "Jane Doe, for Oak Properties", or just "Jane Doe" when the landlord typed the same name the poster gave
create or replace function public.sublease_decider(p_name text, p_landlord text) returns text
language sql immutable as $$
  select case when p_landlord is null or lower(regexp_replace(trim(p_name), '\s+', ' ', 'g')) = lower(regexp_replace(trim(p_landlord), '\s+', ' ', 'g'))
              then p_name else p_name || ', for ' || p_landlord end
$$;

-- Listings with a signed sublease waiting for the landlord: the sublets page shows them as "Pending".
-- Only listing ids (already public); once the Start Date passes without consent the sublease is cancelled (section 3).
create or replace function public.pending_sublets() returns setof bigint
language sql stable security definer set search_path = public as $$
  select distinct s.sublet_id from public.subleases s
   where s.status = 'signed' and s.sublet_id is not null and s.start_date >= public.local_today()
$$;
revoke all on function public.pending_sublets() from public;
grant execute on function public.pending_sublets() to anon, authenticated;

-- E. The landlord's page (rhedr.com/landlord?t=...) -------------------------------------------------------
-- The landlord doesn't sign in: the private link in their email is the key. It works only for that sublease.
create or replace function public.landlord_view(p_token uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare s public.subleases;
begin
  select x.* into s from public.sublease_tokens t join public.subleases x on x.id = t.sublease_id where t.token = p_token;
  if not found or s.status not in ('signed','approved','declined') or s.landlord_ok_at is null then return null; end if;
  return jsonb_build_object(
    'id', s.id, 'status', s.status, 'landlord_status', s.landlord_status, 'template_reviewed', s.template_reviewed,
    'poster_name', s.poster_legal_name, 'student_name', s.student_legal_name, 'landlord_name', s.landlord_name,
    'address', s.address, 'unit', s.unit, 'space', s.space, 'start_date', s.start_date, 'end_date', s.end_date,
    'rent', s.rent, 'deposit', s.deposit, 'signed_at', s.signed_at, 'signed_hash', s.signed_hash,
    'poster_signed_at', s.poster_signed_at, 'student_signed_at', s.student_signed_at,
    'decided_at', s.landlord_decided_at, 'decider', s.landlord_decider, 'note', s.landlord_note,
    'text', public.sublease_text(s));
end $$;

create or replace function public.landlord_decide(p_token uuid, p_approve boolean, p_name text, p_note text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare s public.subleases; nm text := left(public.sublease_clean(p_name), 100); note text := left(nullif(trim(p_note), ''), 1000);
begin
  select x.* into s from public.sublease_tokens t join public.subleases x on x.id = t.sublease_id where t.token = p_token for update of x;
  if not found or s.status not in ('signed','approved','declined') or s.landlord_ok_at is null then raise exception 'This link no longer works. Ask the student for a new one.'; end if;
  if s.landlord_status <> 'pending' then return public.landlord_view(p_token); end if;
  if nm is null or char_length(nm) < 3 then raise exception 'Type your name'; end if;
  if p_approve is null then raise exception 'Choose approve or decline'; end if;
  update public.subleases set status = case when p_approve then 'approved' else 'declined' end,
         landlord_status = case when p_approve then 'approved' else 'declined' end,
         landlord_decided_at = now(), landlord_decider = nm, landlord_note = note, landlord_ip = public.req_ip(),
         decision_emailed_at = null, updated_at = now()
   where id = s.id;
  update public.conversations set deal_status = case when p_approve then 'approved' else 'declined' end where id = s.conversation_id;
  -- approved: the place is taken, so the listing comes off the sublets page (the poster can tap Relist in My sublets)
  if p_approve and s.sublet_id is not null then
    update public.sublets set status = 'taken' where id = s.sublet_id and status = 'live';
    if found then perform public.sublease_log(s.id, 'rhedr', 'Listing marked taken', 'Hidden from the sublets page after the landlord approved'); end if;
  end if;
  perform public.sublease_log(s.id, 'landlord', case when p_approve then 'Landlord approved' else 'Landlord declined' end, nm || coalesce(': ' || note, ''));
  perform public.sublease_note(s.id, case when p_approve
    then 'The landlord approved your sublease (' || public.sublease_decider(nm, s.landlord_name) || '). It''s in effect. Rhedr is emailing you both the final PDF.'
         || case when s.sublet_id is not null then ' Rhedr took the listing off the sublets page. If the deal falls through, the poster can tap Relist in My sublets.' else '' end
    else 'The landlord declined your sublease (' || public.sublease_decider(nm, s.landlord_name) || ')' || coalesce('. Their note: "' || left(note, 300) || '"', '')
         || '. Under section 3 it is cancelled: don''t move in, and any money paid under it is returned within 10 days.' end);
  begin
    perform net.http_post(
      url := 'https://jszujotoetfhywyshxjq.supabase.co/functions/v1/subleases',
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-rhedr-job', (select secret from public.alert_job where id = 1)),
      body := jsonb_build_object('decided', s.id),
      timeout_milliseconds := 60000);
  exception when others then null;
  end;
  return public.landlord_view(p_token);
end $$;

-- F. For the subleases Edge Function (service role only) ------------------------------------------------
-- Everything the PDFs and the emails need, including both students' emails and the audit trail. The copy the
-- parties get leaves out emails, IPs, devices and the log; Rhedr's record copy (records/ folder, admins only) has them.
create or replace function public.sublease_pack(p_id bigint) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('s', to_jsonb(s), 'text', public.sublease_text(s), 'hash', public.sublease_hash(s),
           'poster_email', (select email from auth.users where id = s.poster_id),
           'student_email', (select email from auth.users where id = s.student_id),
           'token', (select token from public.sublease_tokens where sublease_id = s.id),
           'sublet_title', (select coalesce(l.title, c.sublet_title) from public.conversations c left join public.sublets l on l.id = c.sublet_id where c.id = s.conversation_id),
           'events', coalesce((select jsonb_agg(jsonb_build_object('at', e.at, 'actor', e.actor, 'event', e.event, 'detail', e.detail, 'ip', e.ip, 'agent', e.agent) order by e.id)
                                 from public.sublease_events e where e.sublease_id = s.id), '[]'::jsonb))
    from public.subleases s where s.id = p_id $$;

-- What's due on the hourly run: PDFs and emails that didn't go out, and landlord reminders (after 3 and 7 days)
create or replace function public.subleases_due()
returns table (sublease_id bigint, job text)
language sql stable security definer set search_path = public as $$
  select id, 'signed' from public.subleases where status in ('signed','approved','declined') and signed_emailed_at is null and signed_at > now() - interval '14 days'
  union all
  select id, 'decided' from public.subleases where status in ('approved','declined') and signed_emailed_at is not null and decision_emailed_at is null
     and landlord_decided_at > now() - interval '14 days'
  union all
  select id, 'remind' from public.subleases where status = 'signed' and landlord_status = 'pending' and signed_emailed_at is not null and landlord_ok_at is not null
     and landlord_sent_at < now() - interval '3 days' and (landlord_reminded_at is null or (landlord_reminded_at < now() - interval '4 days' and landlord_reminded_at < landlord_sent_at + interval '5 days'))
     and landlord_sent_at > now() - interval '30 days'
  limit 50 $$;

-- What Rhedr read in the chat, filled in only while the poster hasn't saved the details yet
create or replace function public.sublease_apply_chat(p_id bigint, p jsonb) returns text[]
language plpgsql security definer set search_path = public as $$
declare s public.subleases; done text[] := '{}';
begin
  select * into s from public.subleases where id = p_id for update;
  if not found or s.status <> 'draft' or s.details_saved_at is not null then return done; end if;
  if (p ->> 'rent') ~ '^\d+$' and (p ->> 'rent')::int between 50 and 6000 and (p ->> 'rent')::int is distinct from s.rent then
    update public.subleases set rent = (p ->> 'rent')::int where id = p_id; done := done || 'rent'::text; end if;
  if (p ->> 'deposit') ~ '^\d+$' and (p ->> 'deposit')::int between 0 and 12000 then
    update public.subleases set deposit = (p ->> 'deposit')::int where id = p_id; done := done || 'deposit'::text; end if;
  if (p ->> 'start_date') ~ '^\d{4}-\d\d-\d\d$' and (p ->> 'start_date')::date is distinct from s.start_date
     and (p ->> 'start_date')::date < coalesce(nullif(p ->> 'end_date', '')::date, s.end_date) then
    update public.subleases set start_date = (p ->> 'start_date')::date where id = p_id; done := done || 'start date'::text; end if;
  if (p ->> 'end_date') ~ '^\d{4}-\d\d-\d\d$' and (p ->> 'end_date')::date is distinct from s.end_date
     and (p ->> 'end_date')::date > (select start_date from public.subleases where id = p_id) then
    update public.subleases set end_date = (p ->> 'end_date')::date where id = p_id; done := done || 'end date'::text; end if;
  if (p ->> 'rent_due_day') ~ '^\d+$' and (p ->> 'rent_due_day')::int between 1 and 28 and (p ->> 'rent_due_day')::int <> 1 then
    update public.subleases set rent_due_day = (p ->> 'rent_due_day')::int where id = p_id; done := done || 'rent due day'::text; end if;
  if nullif(trim(p ->> 'utilities_note'), '') is not null then
    update public.subleases set utilities_note = left(public.mask_text(public.sublease_clean(p ->> 'utilities_note')), 300) where id = p_id;
    done := done || 'utilities'::text; end if;
  if cardinality(done) > 0 then
    update public.subleases set filled_from_chat = done, updated_at = now() where id = p_id;
    perform public.sublease_log(p_id, 'rhedr', 'Filled in from the chat', array_to_string(done, ', '));
  end if;
  return done;
end $$;

-- G. Admin (rhedr.com/admin) ----------------------------------------------------------------------------
drop function if exists public.sublease_admin_list();
create or replace function public.sublease_admin_list()
returns table (id bigint, created_at timestamptz, status text, landlord_status text, sublet_title text, address text,
               start_date date, end_date date, rent int, deposit int, poster_email text, student_email text,
               poster_name text, student_name text, landlord_name text, landlord_email text, signed_at timestamptz,
               landlord_decided_at timestamptz, landlord_note text, pdf_path text, signed_emailed_at timestamptz, conversation_id bigint,
               poster_signed_at timestamptz, poster_sig_ip text, poster_sig_agent text, student_signed_at timestamptz, student_sig_ip text,
               student_sig_agent text, landlord_ip text, record_path text, landlord_ok_at timestamptz, landlord_free_mail boolean)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  return query
    select s.id, s.created_at, s.status, s.landlord_status, coalesce(l.title, c.sublet_title), s.address, s.start_date, s.end_date, s.rent, s.deposit,
           pu.email::text, su.email::text, s.poster_legal_name, s.student_legal_name, s.landlord_name, s.landlord_email, s.signed_at,
           s.landlord_decided_at, s.landlord_note, s.pdf_path, s.signed_emailed_at, s.conversation_id,
           s.poster_signed_at, s.poster_sig_ip, s.poster_sig_agent, s.student_signed_at, s.student_sig_ip, s.student_sig_agent, s.landlord_ip, s.record_path,
           s.landlord_ok_at, public.sublease_free_mail(s.landlord_email)
      from public.subleases s
      left join public.conversations c on c.id = s.conversation_id
      left join public.sublets l on l.id = s.sublet_id
      left join auth.users pu on pu.id = s.poster_id
      left join auth.users su on su.id = s.student_id
     order by (s.status = 'signed' and s.landlord_status = 'pending' and s.landlord_ok_at is null) desc, s.updated_at desc
     limit 300;
end $$;

-- Rhedr's check of the landlord's email (rhedr.com/admin). OK: the landlord gets the approval link now.
-- Not OK: the students are told, and the poster can change the email (Sublease, "Wrong landlord email?").
create or replace function public.sublease_landlord_check(p_id bigint, p_ok boolean, p_note text default null) returns text
language plpgsql security definer set search_path = public as $$
declare s public.subleases; note text := left(nullif(trim(p_note), ''), 300);
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  select * into s from public.subleases where id = p_id for update;
  if not found then raise exception 'No such sublease'; end if;
  if s.status <> 'signed' or s.landlord_status <> 'pending' then raise exception 'The landlord already answered'; end if;
  if s.landlord_ok_at is not null then return 'already sent'; end if;
  if p_ok then
    update public.subleases set landlord_ok_at = now(), landlord_sent_at = now(), landlord_sends = landlord_sends + 1, updated_at = now() where id = p_id;
    perform public.sublease_log(p_id, 'admin', 'Landlord email checked by Rhedr', s.landlord_email || coalesce(' · ' || note, ''));
    perform public.sublease_note(p_id, 'Rhedr checked the landlord''s email and asked ' || s.landlord_name || ' to approve the sublease. They get a reminder after 3 days.');
    begin
      perform net.http_post(
        url := 'https://jszujotoetfhywyshxjq.supabase.co/functions/v1/subleases',
        headers := jsonb_build_object('Content-Type', 'application/json', 'x-rhedr-job', (select secret from public.alert_job where id = 1)),
        body := jsonb_build_object('send_landlord', p_id),
        timeout_milliseconds := 60000);
    exception when others then null;
    end;
    return 'sent';
  end if;
  perform public.sublease_log(p_id, 'admin', 'Landlord email not confirmed by Rhedr', s.landlord_email || coalesce(' · ' || note, ''));
  perform public.sublease_note(p_id, 'Rhedr couldn''t confirm that ' || s.landlord_email || ' belongs to the landlord or property manager'
    || coalesce(' (' || note || ')', '') || '. The poster can open "Sublease" and fix the landlord''s email (use the one on the lease or the property manager''s website).');
  return 'asked to fix';
end $$;
drop function if exists public.sublease_stats();
create or replace function public.sublease_stats()
returns table (drafts bigint, waiting_landlord bigint, approved bigint, declined bigint, to_check bigint)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'Admins only'; end if;
  return query select count(*) filter (where status = 'draft'), count(*) filter (where status = 'signed'),
                      count(*) filter (where status = 'approved'), count(*) filter (where status = 'declined'),
                      count(*) filter (where status = 'signed' and landlord_status = 'pending' and landlord_ok_at is null)
                 from public.subleases;
end $$;
-- When a lawyer has reviewed the template text: new subleases stop saying "pending lawyer review".
-- Run in the SQL Editor:  update public.site_settings set sublease_template_reviewed = true where id = 1;

-- H. Who can call what ------------------------------------------------------------------------------------
revoke all on function public.req_header(text), public.req_ip(), public.req_agent(), public.sublease_log(bigint, text, text, text),
  public.sublease_note(bigint, text), public.sublease_changed(bigint, text, text), public.sublease_pack(bigint),
  public.sublease_sig_key(public.subleases),
  public.subleases_due(), public.sublease_apply_chat(bigint, jsonb), public.sublease_text(public.subleases),
  public.sublease_hash(public.subleases), public.sublease_missing(public.subleases) from public, anon, authenticated;
revoke all on function public.sublease_start(bigint), public.my_sublease(bigint), public.sublease_save(bigint, jsonb),
  public.sublease_set_name(bigint, text), public.sublease_sign(bigint, text, text, boolean), public.sublease_landlord_resend(bigint, text),
  public.landlord_view(uuid), public.landlord_decide(uuid, boolean, text, text), public.sublease_admin_list(), public.sublease_stats(),
  public.sublease_landlord_check(bigint, boolean, text) from public, anon;
grant execute on function public.sublease_start(bigint), public.my_sublease(bigint), public.sublease_save(bigint, jsonb),
  public.sublease_set_name(bigint, text), public.sublease_sign(bigint, text, text, boolean), public.sublease_landlord_resend(bigint, text),
  public.sublease_admin_list(), public.sublease_stats(), public.sublease_landlord_check(bigint, boolean, text) to authenticated;
grant execute on function public.landlord_view(uuid), public.landlord_decide(uuid, boolean, text, text) to anon, authenticated;
grant execute on function public.sublease_pack(bigint), public.subleases_due(), public.sublease_apply_chat(bigint, jsonb),
  public.sublease_text(public.subleases), public.sublease_hash(public.subleases) to service_role;

-- The Edge Function signs in as service_role, which needs table access spelled out in this project
grant select, insert, update, delete on public.subleases, public.sublease_tokens, public.sublease_events to service_role;
grant usage, select on all sequences in schema public to service_role;

-- I. The signed PDFs ----------------------------------------------------------------------------------------
-- Private folder. <sublease id>/<name>.pdf is the parties' copy: each of the two students can open their own, and
-- admins can open all. records/<sublease id>/<name>-record.pdf is Rhedr's record copy with emails, IPs, devices and
-- the full log: only admins can open those ("records" is never a sublease id). Only the Edge Function writes here.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('subleases', 'subleases', false, 10485760, array['application/pdf'])
on conflict (id) do nothing;
create or replace function public.sublease_file_ok(p_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_admin() or exists (
    select 1 from public.subleases s
     where s.id::text = split_part(p_name, '/', 1) and auth.uid() in (s.poster_id, s.student_id)) $$;
revoke all on function public.sublease_file_ok(text) from public, anon;
grant execute on function public.sublease_file_ok(text) to authenticated;
drop policy if exists "subleases: the two students and admins read" on storage.objects;
create policy "subleases: the two students and admins read" on storage.objects for select to authenticated
  using (bucket_id = 'subleases' and public.sublease_file_ok(name));

-- J. Every hour: PDFs or emails that didn't go out the first time, and landlord reminders --------------------
select cron.unschedule(jobid) from cron.job where jobname = 'subleases';
select cron.schedule('subleases', '17 * * * *', $job$
  select net.http_post(
    url := 'https://jszujotoetfhywyshxjq.supabase.co/functions/v1/subleases',
    headers := jsonb_build_object('Content-Type', 'application/json',
                                  'x-rhedr-job', (select secret from public.alert_job where id = 1)),
    body := '{}'::jsonb,
    timeout_milliseconds := 120000)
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
