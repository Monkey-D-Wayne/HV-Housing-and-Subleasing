# Turning on real sublets (about 20 minutes, free)

Until these steps are done, the Sublets page runs in **demo mode**: it shows example listings, and anything posted is saved only in that one browser. After these steps, students can sign in with their psu.edu email, post sublets with photos, and contact each other.

Everything below is free. Supabase's free plan holds 500 MB of listings and 1 GB of photos, which is thousands of sublets.

## 1. Make a Supabase project
1. Go to https://supabase.com and click **Start your project**. Sign up with your Rhedr Google account (boaz@rhedr.com).
2. Click **New project**. If it asks for an organization, make one called "Rhedr" on the **Free** plan.
3. Project name: `rhedr`. Click **Generate a password** and save it somewhere safe (you will rarely need it). Region: **East US (North Virginia)**. Click **Create new project** and wait about 2 minutes.

## 2. Create the database
1. In the left sidebar, click **SQL Editor**, then **+ New query**.
2. Open `supabase/setup.sql` from this repository on GitHub, click the **Copy raw file** button (two squares icon), and paste it into the editor.
3. Click **Run** (bottom right). It should say "Success. No rows returned". If it asks about "destructive operations", click **Run this query**.

## 3. Copy your two keys into config.js
1. In the left sidebar, click the gear (**Project Settings**), then **Data API** (or **API**). Copy the **Project URL** (looks like `https://abcdxyz.supabase.co`).
2. Click **API Keys**. Copy the **Publishable key** (starts with `sb_publishable_`). If you only see "Legacy API keys", copy the **anon public** key instead. **Never** copy the `secret` or `service_role` key: that one must stay private.
3. On GitHub, open `config.js` in this repository, click the pencil (Edit), and paste them between the quotes:
   ```js
   supabaseUrl: "https://abcdxyz.supabase.co",
   supabaseKey: "sb_publishable_xxxxxxxx"
   ```
   Click **Commit changes**, then **Commit changes** again. The site updates in about a minute. The publishable key is meant to be public; the database rules in `setup.sql` are what protect the data.

## 4. Tell Supabase where the site lives
1. Left sidebar: **Authentication**, then **URL Configuration**.
2. **Site URL**: `https://rhedr.com/sublets.html`, then **Save**.
3. Under **Redirect URLs** click **Add URL**: `https://rhedr.com/**`, then **Save URLs**. Add `https://www.rhedr.com/**` the same way.

## 5. Let Supabase email sign-in codes to students
Supabase's built-in email only sends to people on your own Supabase team, so students won't get codes until you connect a sender. Rhedr sends codes through Resend (https://resend.com) from `noreply@send.rhedr.com`. Sign in to Resend as boaz@rhedr.com. The `send.rhedr.com` domain is verified there with DNS records in Vercel.

1. In Resend, open **API Keys**, click **Create API Key**, name it `Supabase`, permission **Sending access**, and copy the key (it starts with `re_`).
2. In Supabase: **Authentication**, then **Emails** (or **Email**), then the **SMTP Settings** tab. Turn on **Enable Custom SMTP** and fill in:
   - Sender email: `noreply@send.rhedr.com`
   - Sender name: `Rhedr`
   - Host: `smtp.resend.com`
   - Port: `465`
   - Username: `resend`
   - Password: the Resend API key
   Click **Save changes**.
3. Still under **Emails**, open the **Templates** tab, then **Magic Link**. Replace the message body with:
   ```html
   <h2>Your Rhedr code</h2>
   <p>Your sign-in code is <b style="font-size:22px">{{ .Token }}</b></p>
   <p>Type this code on the Rhedr page to sign in. It expires in 1 hour.</p>
   <p>If you didn't ask for this, you can ignore this email.</p>
   ```
   Subject: `Your Rhedr sign-in code`. Click **Save changes**.
   Leave the sign-in link out on purpose: Penn State's Microsoft security opens every link in incoming mail, which uses up the one-time code before the student can type it. Then open the **Confirm signup** template and paste the same subject and body there too. A student's very first sign-in uses Confirm signup, later ones use Magic Link, so both need the code. Click **Save changes**.
4. While testing, every sent code shows in Resend under **Emails**, with whether it was delivered.
5. Optional but helpful: **Authentication**, **Rate Limits**, set "emails sent per hour" to 100.

## 5b. Only let psu.edu emails sign up
The site already asks for a psu.edu email, but someone could skip the page and ask Supabase directly. This hook makes Supabase itself refuse other emails, so no code is ever sent to them.
1. Make sure you ran the latest `supabase/setup.sql` (step 2). It creates the `hook_psu_only` function.
2. Left sidebar: **Authentication**, then **Auth Hooks** (under Configuration).
3. Click **Add a new hook**, then **Before User Created**.
4. Hook type: **Postgres**. Schema: `public`. Function: `hook_psu_only`. Click **Create hook**.
5. Test it: on the Sublets page nothing changes for psu.edu emails. Other emails now get "Only Penn State (@psu.edu) emails can sign up."

## 6. Try it
Open https://rhedr.com/sublets.html. The yellow "Demo mode" box should be gone. Click **Sign in**, enter your psu.edu email, type the code from the email, then **Post a sublet**.

## 7. Lease checks

Students can add proof they live at the place (a lease page or a bill). An AI reads it, compares it with the listing, and you approve or reject it on the admin page. Approved listings get the **Lease checked** badge, rank first, and show under the **Lease checked** tab. The file is deleted once it's decided.

### 7a. Update the database (2 minutes)
1. Open the [Supabase SQL Editor](https://supabase.com/dashboard/project/jszujotoetfhywyshxjq/sql/new).
2. Open [supabase/setup.sql on GitHub](https://github.com/Monkey-D-Wayne/hv-housing-and-subleasing/blob/main/supabase/setup.sql), click the **Copy raw file** button (two squares), paste it into the editor and click **Run**. If it asks about "destructive operations", click **Run this query**. Running it again is safe.

### 7b. Admins
`setup.sql` makes **boaz@rhedr.com** the admin. Admin emails don't need to be psu.edu: anyone listed in the **admins** table can sign in at https://rhedr.com/admin with a code sent to that email. To add someone, open the [Table Editor](https://supabase.com/dashboard/project/jszujotoetfhywyshxjq/editor), click **admins**, then **Insert**, **Insert row**, type their email in lowercase and click **Save**. Admins can review lease proofs but can't post sublets unless they also use a psu.edu email.

### 7c. Turn on the AI reader (10 minutes, optional, costs a little)
Without this, every proof simply waits for you to open the file and decide. With it, each proof arrives already read and marked green, yellow or red.
1. Go to https://console.anthropic.com and sign in with boaz@rhedr.com. Add a payment method and a small amount of credit (for example $5) under **Billing**. Each lease costs roughly a few cents to read (an estimate; long PDFs cost more).
2. Click **API keys**, then **Create key**, name it `rhedr-lease-checks`, and copy it (it starts with `sk-ant-`). You can't see it again later.
3. In Supabase, open [Edge Functions secrets](https://supabase.com/dashboard/project/jszujotoetfhywyshxjq/functions/secrets). Add a secret with name `ANTHROPIC_API_KEY` and the key as the value. Click **Save**.
4. Open [Edge Functions](https://supabase.com/dashboard/project/jszujotoetfhywyshxjq/functions), click **Deploy a new function**, then **Via Editor**.
5. Name it exactly `check-lease`. Delete the example code, then paste the whole file [supabase/functions/check-lease/index.ts](https://github.com/Monkey-D-Wayne/hv-housing-and-subleasing/blob/main/supabase/functions/check-lease/index.ts) (use **Copy raw file** again). Click **Deploy function**.
6. Test it: on https://rhedr.com/admin, a waiting proof has a **Read with AI** button. Press it; after a few seconds it shows green, yellow or red.

### The two switches on the admin page
- **Require lease proof to post**: off by default. Off means proof is optional and earns the badge. On means every new post needs a proof and stays hidden until you approve it. You can flip it back any time.
- **Approve green checks automatically**: off by default. On means a proof where the name, address, dates and rent all match gets the badge right away without you. Yellow and red always wait for you. Leave it off until you've seen the AI get a few right.

## 8. Sublet alerts

Students click **Get alerts** on the Sublets page, pick what they want (room or whole place, bedrooms, max price, walk to Old Main, dates, building) and choose **once a day** or **as they're posted**. When a new sublet matches, the `send-alerts` Edge Function emails them through Resend from `noreply@send.rhedr.com`. Alerts are set to **lease-checked sublets only** unless the student unticks it, and lease-checked sublets always come first (cheaper first when two tie). Nobody gets the same sublet twice, and nobody gets alerts about their own post. Every email has links to turn off that alert or all alerts, and Gmail and Outlook show their own one-click unsubscribe too.

### 8a. Update the database
Run the latest `supabase/setup.sql` in the [SQL Editor](https://supabase.com/dashboard/project/jszujotoetfhywyshxjq/sql/new), the same way as step 7a. It adds the alert tables and schedules `send-alerts` to run every 15 minutes (it uses the `pg_cron` and `pg_net` extensions, which the file turns on).

### 8b. A Resend key for the function
1. In [Resend API Keys](https://resend.com/api-keys) (signed in as boaz@rhedr.com), click **Create API Key**. Name `rhedr-alerts`, permission **Sending access**, domain `send.rhedr.com`. Copy the key (starts with `re_`).
2. In Supabase [Edge Functions secrets](https://supabase.com/dashboard/project/jszujotoetfhywyshxjq/functions/secrets), add a secret named `RESEND_API_KEY` with that key. Click **Save**.

### 8c. Deploy the function
1. [Edge Functions](https://supabase.com/dashboard/project/jszujotoetfhywyshxjq/functions), **Deploy a new function**, **Via Editor**.
2. Name it exactly `send-alerts`. Delete the example code, paste the whole file [supabase/functions/send-alerts/index.ts](https://github.com/Monkey-D-Wayne/hv-housing-and-subleasing/blob/main/supabase/functions/send-alerts/index.ts), click **Deploy function**.
3. Open the function's **Details** (or **Settings**) tab and turn **off** the JWT check (called "Enforce JWT verification" or "Verify JWT"). Save. The scheduled job and email apps' unsubscribe buttons can't sign in, so the function checks its own private key instead.

### 8d. Send yourself a test
1. On https://rhedr.com/sublets, sign in with your psu.edu email, click **Get alerts** and save any alert.
2. In the SQL Editor, run:
   ```sql
   select net.http_post(
     url := 'https://jszujotoetfhywyshxjq.supabase.co/functions/v1/send-alerts',
     headers := jsonb_build_object('Content-Type','application/json','x-rhedr-job',(select secret from public.alert_job)),
     body := '{"test": true}'::jsonb);
   ```
   That emails the newest alert's owner a sample (subject starts with "[Test]") with up to 3 live sublets. It needs at least one live sublet. Nothing is marked as sent.
3. To see what the function answered, run `select status_code, content from net._http_response order by id desc limit 1;`
4. Use `{"dry_run": true}` instead of `{"test": true}` to see who would get what right now without sending anything.

### Running alerts
- How many students have alerts on: `select * from public.alert_stats();` while signed in as an admin, or **Table Editor**, `saved_searches`.
- Every alert email shows in Resend under **Emails**, with whether it was delivered.
- To pause all alert emails: `select cron.unschedule('send-alerts');`. Running `setup.sql` again turns them back on.

## 9. Messages between students

Students tap **Message** on a sublet and chat on Rhedr. Nobody sees the other's email at first. Until both students have **signed the sublease on Rhedr** (section 10), the database hides phone numbers, emails, links and Venmo / Cash App / Instagram style handles in every message before it's saved (and in listing descriptions). Once both signed, each sees the other's psu.edu email at the top of the chat. Tapping **We agreed on Rhedr** together is what makes the sublease to sign.

Only the two students in a chat can read it. You see a chat only when one of them reports it, under **Chat reports** on https://rhedr.com/admin. When someone gets a message and doesn't read it within about 2 minutes, the `chat-emails` Edge Function emails them "you have a new message" through Resend (at most once every 30 minutes per chat).

### 9a. Update the database (do this before the new site goes live)
1. Open the [SQL Editor](https://supabase.com/dashboard/project/jszujotoetfhywyshxjq/sql/new).
2. Paste the whole file [supabase/messaging.sql](https://github.com/Monkey-D-Wayne/hv-housing-and-subleasing/blob/main/supabase/messaging.sql) and click **Run**. It's safe to run again.

### 9b. Deploy the email function
1. [Edge Functions](https://supabase.com/dashboard/project/jszujotoetfhywyshxjq/functions), **Deploy a new function**, **Via Editor**.
2. Name it exactly `chat-emails`. Delete the example code, paste the whole file [supabase/functions/chat-emails/index.ts](https://github.com/Monkey-D-Wayne/hv-housing-and-subleasing/blob/main/supabase/functions/chat-emails/index.ts), click **Deploy function**.
3. In the function's **Details** (or **Settings**) tab, turn **off** "Verify JWT" and save, the same as `send-alerts`. It uses the same `RESEND_API_KEY` secret (emails) and `ANTHROPIC_API_KEY` secret (the AI check on suspicious messages), which are already set.

### 9c. Try it with two accounts
1. Sign in on https://rhedr.com/sublets with one psu.edu email and post a test sublet (or use one that's live).
2. In a private window (or another browser), sign in with a second psu.edu email, open that sublet and tap **Message**.
3. Type a phone number in a message: it should show as "[contact info hidden]".
4. Tap **We agreed on Rhedr** on both sides. Rhedr makes the sublease; the emails show only after you both sign it (section 10).
5. To see who'd get a new-message email right now without sending anything, run in the SQL Editor:
   ```sql
   select net.http_post(
     url := 'https://jszujotoetfhywyshxjq.supabase.co/functions/v1/chat-emails',
     headers := jsonb_build_object('Content-Type','application/json','x-rhedr-job',(select secret from public.alert_job)),
     body := '{"dry_run": true}'::jsonb);
   ```
   then `select status_code, content from net._http_response order by id desc limit 1;`

### 9d. How the contact filter works
Before a sublease is signed, every message goes through these, in the database (`supabase/messaging.sql`, sections B and C):
1. **Lookalike letters undone**: Cyrillic or Greek letters, fancy fonts, fullwidth letters, emoji letters and digits (🅶, 8️⃣), accents and invisible characters.
2. **The rules**: emails (also "at" / "dot" / "(at)" / "[dot]" written out), Penn State access IDs, phone numbers, links, Venmo / Cash App / Zelle / PayPal / Instagram / Snapchat / WhatsApp / Telegram / Discord / GroupMe / Facebook / LinkedIn / TikTok handles, "my username is ...", "@handle", "$cashtag".
3. **A second reading** with the tricks undone: numbers spelled out or mixed ("eight 1 four", "double five"), leetspeak ("gm4il", "v3nmo"), spaced or split words ("g m a i l", "insta gram", "p s u . e d u", "gee mail"). If this finds something, the whole message is hidden.
4. **Messages read together**: the sender's messages from the last 15 minutes ("814" / "555" / "1234"). If together they show contact info, all the pieces are hidden. A 4th very short message (5 characters or less) in a row, with no reply in between, is refused. A lone username-like word sent right after a hidden message is hidden too.
5. **AI check**: messages that pass all of that but look suspicious (numbers, "add me", odd spacing, "X is Y" where Y could be a username, a lone username-like word) go to the `chat-emails` function, which asks Claude Haiku (a small, cheap model, using the same `ANTHROPIC_API_KEY` as lease checks) and hides the message if it's a disguised way to share contact info. At most 60 checks per student per day. This takes a second or two, so the other student may see the text briefly before it's hidden.
6. **Automatic flags**: when 3 of one student's messages in a chat were hidden, the chat shows up under **Chat reports** as "Rhedr (automatic flag)", and boaz@rhedr.com gets an email with a link straight to it (student reports email you too). Each report shows the flagged student with a **Limit** button and a **Why flagged?** pop-up listing what the hidden messages really said, when, and what caught them (a rule, pieces, or the AI). Only admins can see that text.
7. **Limited students** can still read their chats but can't send messages or start new chats; they see a short note saying messaging is paused and to write to support@rhedr.com. **Unlimit** undoes it.

The test list is `tests/contact-filter-cases.json` (tricks that must be hidden and normal messages that must stay). `node tests/contact-filter.test.js` checks the copy in `sublets.js`.

### Running messages
- Numbers (chats, messages this week, how many agreed, how many had contact info hidden): the **Chat reports** tab on rhedr.com/admin.
- To pause new-message emails: `select cron.unschedule('chat-emails');`. Running `messaging.sql` again turns them back on.

## Running it day to day
- **Listings waiting for review** (they mentioned wire transfers, WhatsApp, "I'm out of the country", or got 3 reports): **Table Editor**, `sublets`, click **Filter**, `status` equals `review`. Double-click the status cell and change it to `live` (looks fine) or `removed` (scam).
- **Lease checks**: open https://rhedr.com/admin (see section 7). Each proof shows the listing next to what the AI read, with green, yellow or red. Press **Approve** or pick a reason and press **Reject**. The file is deleted right after.
- **Reports**: listings: **Table Editor**, `sublet_reports`. Chats: **Chat reports** on rhedr.com/admin.
- **Landlord emails to check** (every signed sublease, emailed to boaz@rhedr.com): rhedr.com/admin, **Subleases**. Check the email really belongs to the landlord or property manager (compare it with the building's or manager's website; a **Personal email** badge means Gmail, Yahoo, psu.edu or similar, so look closer). Press **Looks right: send the link**, or **Can't confirm** to ask the poster to fix it. The landlord gets nothing until you press it.
- The free plan pauses a project after a week with no visits. If that happens, open the Supabase dashboard and click **Restore**. Once students use the site regularly it stays awake.

## 10. Signing the sublease on Rhedr, and the landlord's approval

When both students tap **We agreed on Rhedr**, Rhedr makes a sublease from the listing, and the `subleases` Edge Function reads the chat (with Claude Haiku) to fill in a different rent, deposit or dates they settled on. The poster checks the details and adds the landlord's name and email. Each student types their full legal name, then both sign (typed name + "I agree" box). Rhedr records the time, IP address and device, and the SHA-256 fingerprint of the exact text signed. Any change after someone signed clears both signatures.

Once both signed:
- Each sees the other's psu.edu email (this used to happen right after both tapped agree), and messages are no longer masked.
- The `subleases` function makes the signed PDF (with a signature page and an audit trail), keeps it in the private `subleases` storage folder (Rhedr's copy), emails it to both students, and emails the landlord a private link to **rhedr.com/landlord** to approve or decline, with the PDF attached. The landlord doesn't need an account.
- While the landlord hasn't answered, the listing stays public with a **Pending** label (and "Live · Pending landlord" in the poster's My sublets), so other students can still message in case it falls through.
- If the landlord **approves**, Rhedr marks the listing **Taken**, which hides it from the sublets page, and tells both students in the chat and the final email. If the deal falls through, the poster taps **Relist** in My sublets. If the landlord **declines**, the listing stays up and the Pending label goes away.
- The landlord's answer shows in the chat, and both students get the final PDF. Landlords who don't answer get a reminder after 3 days and after 7 days. The poster can fix the landlord's email and send again.

The template says **"Draft template, pending lawyer review"** on the page, in the PDF and in the emails until you turn it off (step 10d). Signed subleases are listed under **Subleases** on https://rhedr.com/admin. Each has two PDFs: **Parties' PDF** is what the students and the landlord got (legal names, the place, dates, rent, deposit, signatures with date and time, the landlord's answer; no emails, IP addresses or devices). **Record copy (confidential)** is Rhedr's evidence: the same agreement plus both emails, each signature's IP address and device, the landlord's email and IP, and the full step-by-step log. Only admins can open record copies. Don't send a record copy to anyone unless a signature is disputed or the law requires it. Payments and deposit holding (moat step 5) are not built; `subleases.payment_status` is the hook for them.

### 10a. Update the database (do this before the new site goes live)
1. Open the [SQL Editor](https://supabase.com/dashboard/project/jszujotoetfhywyshxjq/sql/new), click **+ New query**.
2. Paste the whole file [supabase/messaging.sql](https://github.com/Monkey-D-Wayne/hv-housing-and-subleasing/blob/main/supabase/messaging.sql) and click **Run** (it changed too).
3. **+ New query** again. Paste the whole file [supabase/subleases.sql](https://github.com/Monkey-D-Wayne/hv-housing-and-subleasing/blob/main/supabase/subleases.sql) and click **Run**. Both are safe to run again. Chats that already showed emails keep showing them.

### 10b. Deploy the new function
1. [Edge Functions](https://supabase.com/dashboard/project/jszujotoetfhywyshxjq/functions), **Deploy a new function**, **Via Editor**.
2. Name it exactly `subleases`. Delete the example code, paste the whole file [supabase/functions/subleases/index.ts](https://github.com/Monkey-D-Wayne/hv-housing-and-subleasing/blob/main/supabase/functions/subleases/index.ts), click **Deploy function**.
3. In its **Details** (or **Settings**) tab, turn **off** "Verify JWT" and save, like the other two. It uses the `RESEND_API_KEY` and `ANTHROPIC_API_KEY` secrets you already have.
4. Redeploy `chat-emails` too (open it, **Code** tab, paste the new [index.ts](https://github.com/Monkey-D-Wayne/hv-housing-and-subleasing/blob/main/supabase/functions/chat-emails/index.ts), **Deploy**): its AI check now stops only once a sublease is signed.

### 10c. Look at a PDF without sending anything
With a sublease's number (R-12 is `12`), run in the SQL Editor:
```sql
select net.http_post(
  url := 'https://jszujotoetfhywyshxjq.supabase.co/functions/v1/subleases',
  headers := jsonb_build_object('Content-Type','application/json','x-rhedr-job',(select secret from public.alert_job)),
  body := '{"test_pdf": 12}'::jsonb);   -- add "record": true to see the record copy instead
```
then `select status_code, content from net._http_response order by id desc limit 1;` and open the `url` in the answer (it works for 10 minutes).

### 10d. After a lawyer has reviewed the template
The words live in one place: the `sublease_text` function in `supabase/subleases.sql`. Once they're reviewed (and changed if needed), run:
```sql
update public.site_settings set sublease_template_reviewed = true where id = 1;
```
New subleases then drop the "pending lawyer review" notices. Subleases already made keep theirs, because signed text never changes.
