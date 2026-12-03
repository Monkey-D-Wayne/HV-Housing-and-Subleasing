// Rhedr: deposits Edge Function (moat plan step 5, see supabase/deposits.sql).
//
// Rhedr never holds money. Stripe (a licensed payment company) does every money step:
//   * The poster gets a Stripe account (Stripe's own page checks their ID and bank; Rhedr never sees them), set to
//     manual payouts so nothing leaves it until Rhedr asks.
//   * The subtenant pays on Stripe's checkout page. It's a "destination charge": the money lands in the poster's
//     Stripe account and waits there.
//   * 48 hours after move-in (or when the subtenant says all is good, or when Boaz decides a reported problem),
//     Rhedr asks Stripe to pay it out to the poster's bank, or to refund some or all of it to the subtenant.
//
// What it answers
//   From the Sublets page (signed-in student, their Supabase token):
//     {"action": "onboard", "sublease": id}        the poster: a link to Stripe's payout setup page
//     {"action": "onboard_check", "sublease": id}  the poster came back from Stripe: is payout setup done?
//     {"action": "checkout", "deposit": id}        the subtenant: a link to Stripe's checkout page
//   From Stripe (header Stripe-Signature): checkout finished, expired or failed; chargebacks.
//   From the database (header x-rhedr-job, like the other functions):
//     {"settle": id}  pay out or refund a decided deposit    {"claim": id}  email Boaz about a reported problem
//     {}              every hour: releases after 48 hours, and retries
//
// Settings in the Supabase dashboard (Edge Functions, Secrets):
//   STRIPE_SECRET_KEY       Stripe, Developers, API keys, "Secret key". Test keys (sk_test_...) only, until the lawyer okays it.
//   STRIPE_WEBHOOK_SECRET   Stripe, Developers, Webhooks, this endpoint's "Signing secret" (whsec_...)
//   DEPOSITS_LIVE_APPROVED  leave it unset. Set to "yes" only after the lawyer okayed live deposits; without it,
//                           a live key (sk_live_...) is refused.
//   RESEND_API_KEY          already there (emails to Boaz)
//   "Verify JWT" OFF        Stripe can't send a Supabase token. The function checks each caller itself.
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2.119.0";
import Stripe from "npm:stripe@17.7.0";

const SITE = Deno.env.get("SITE_URL") ?? "https://rhedr.com";
const FROM = Deno.env.get("SUBLEASE_FROM") ?? "Rhedr <noreply@send.rhedr.com>";
const ADMIN_EMAIL = Deno.env.get("ADMIN_EMAIL") ?? "boaz@rhedr.com";
const KEY = Deno.env.get("STRIPE_SECRET_KEY") ?? "";
const MODE: "test" | "live" | null = /^(sk|rk)_test_/.test(KEY) ? "test" : /^(sk|rk)_live_/.test(KEY) ? "live" : null;
// A live key does nothing until the lawyer okayed live deposits (see SUBLETS-SETUP.md section 11)
const LIVE_OK = (Deno.env.get("DEPOSITS_LIVE_APPROVED") ?? "").trim().toLowerCase() === "yes";
const BLOCKED = !MODE ? "Add the STRIPE_SECRET_KEY secret in Supabase first"
  : MODE === "live" && !LIVE_OK ? "Live deposits are switched off until the lawyer okays them (DEPOSITS_LIVE_APPROVED)" : "";

const stripe = new Stripe(KEY || "sk_test_missing", { httpClient: Stripe.createFetchHttpClient() });
const crypto = Stripe.createSubtleCryptoProvider();

const CORS = { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json", ...CORS } });
const esc = (s: unknown) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));
const money = (n: number | null) => (n == null ? "" : "$" + Number(n).toLocaleString("en-US"));
const msg = (e: unknown) => String((e as Error)?.message ?? e);
// a problem the student should read (shown on the page as is)
class Say extends Error {}

type S = Record<string, any>;
type Pack = { d: S | null; s: S | null; offered: boolean; site_mode: string; poster_email: string; student_email: string; accounts: S[] };

async function pack(admin: SupabaseClient, sublease: number | null, deposit: number | null = null): Promise<Pack> {
  const { data, error } = await admin.rpc("deposit_pack", { p_sublease: sublease, p_deposit: deposit });
  if (error) throw new Error(error.message);
  return data as Pack;
}
const place = (s: S) => s.address + (s.unit ? `, Unit ${s.unit}` : "");
const chatUrl = (s: S, extra = "") => `${SITE}/sublets?chat=${s.conversation_id}${extra}`;

/* ---------- the poster's Stripe account ---------- */
async function accountReady(acct: string) {
  const a = await stripe.accounts.retrieve(acct);
  return !!(a.payouts_enabled && a.capabilities?.transfers === "active");
}

async function onboard(admin: SupabaseClient, uid: string, sublease: number) {
  const p = await pack(admin, sublease);
  const s = p.s;
  if (!s || s.poster_id !== uid) throw new Say("Only the student who posted the sublet can set up the deposit payout");
  if (!p.offered) throw new Say("Deposit protection isn't available for this sublease");
  if (p.site_mode !== "live" && MODE !== "test") throw new Say("Deposits are in test mode, but the Stripe key isn't a test key");
  if (p.site_mode === "live" && MODE !== "live") throw new Say("Deposits are live, but the Stripe key is a test key");
  const acc = p.accounts.find((a) => a.mode === MODE);
  if (!acc?.terms_at) throw new Say("Agree to the deposit protection terms first");
  let acct: string = acc.stripe_account;
  if (!acct) {
    // An Express-style account: Stripe collects and checks everything; Rhedr pays Stripe's fees and covers chargebacks.
    // Manual payouts: the money waits in this account until Rhedr asks Stripe to pay it out.
    const a = await stripe.accounts.create({
      country: "US",
      email: p.poster_email,
      business_type: "individual",
      controller: { fees: { payer: "application" }, losses: { payments: "application" }, stripe_dashboard: { type: "express" }, requirement_collection: "stripe" },
      capabilities: { transfers: { requested: true } },
      business_profile: { mcc: "6513", product_description: "Security deposit for a student sublet arranged on Rhedr (rhedr.com)", url: SITE },
      settings: { payouts: { schedule: { interval: "manual" }, statement_descriptor: "RHEDR DEPOSIT" } },
      metadata: { rhedr_user: uid },
    }, { idempotencyKey: `acct-${uid}-${MODE}` });
    acct = a.id;
    const { error } = await admin.rpc("deposit_account_set", { p_user: uid, p_mode: MODE, p_account: acct, p_ready: false, p_sublease: sublease });
    if (error) throw new Error(error.message);
  } else if (await accountReady(acct)) {
    await admin.rpc("deposit_account_set", { p_user: uid, p_mode: MODE, p_account: acct, p_ready: true, p_sublease: sublease });
    return { ready: true };
  }
  const link = await stripe.accountLinks.create({
    account: acct, type: "account_onboarding",
    refresh_url: chatUrl(s, `&payouts=retry&sublease=${sublease}`),
    return_url: chatUrl(s, `&payouts=done&sublease=${sublease}`),
  });
  return { url: link.url };
}

async function onboardCheck(admin: SupabaseClient, uid: string, sublease: number) {
  const p = await pack(admin, sublease);
  if (!p.s || p.s.poster_id !== uid) throw new Say("Only the student who posted the sublet can do this");
  const acc = p.accounts.find((a) => a.mode === MODE);
  if (!acc?.stripe_account) return { ready: false };
  const ready = await accountReady(acc.stripe_account);
  const { error } = await admin.rpc("deposit_account_set", { p_user: uid, p_mode: MODE, p_account: acc.stripe_account, p_ready: ready, p_sublease: sublease });
  if (error) throw new Error(error.message);
  return { ready };
}

/* ---------- the subtenant pays ---------- */
async function checkout(admin: SupabaseClient, uid: string, depositId: number) {
  const p = await pack(admin, null, depositId);
  const d = p.d, s = p.s;
  if (!d || !s || s.student_id !== uid) throw new Say("Only the subtenant can pay the deposit");
  if (d.mode !== MODE) throw new Say("This deposit was started in another mode. Ask Rhedr at support@rhedr.com.");
  if (d.status === "canceled" || d.status === "failed") throw new Say("That payment page expired. Tap Pay the deposit again.");
  if (d.status !== "paying") throw new Say(d.status === "processing" ? "Your bank payment is on its way. Stripe is confirming it." : "The deposit is already paid");
  if (d.checkout_session) {   // reuse an open checkout page; make a new one if it expired
    const old = await stripe.checkout.sessions.retrieve(d.checkout_session);
    if (old.status === "open" && old.url) return { url: old.url };
    if (old.status === "complete") throw new Say("Your payment went through. Stripe is confirming it; refresh in a minute.");
  }
  if (!d.poster_account || !(await accountReady(d.poster_account))) throw new Say("The poster's Stripe payout setup isn't finished yet");
  const session = await stripe.checkout.sessions.create({
    mode: "payment",
    payment_method_types: ["card", "us_bank_account"],
    customer_email: p.student_email,
    client_reference_id: String(d.id),
    line_items: [{
      quantity: 1,
      price_data: {
        currency: "usd", unit_amount: d.amount * 100,
        product_data: { name: `Security deposit, sublease R-${s.id}`, description: `${place(s)}. Paid to ${s.poster_legal_name}, held by Stripe until 48 hours after move-in.` },
      },
    }],
    payment_intent_data: {
      transfer_data: { destination: d.poster_account },
      description: `Rhedr deposit D-${d.id} for sublease R-${s.id}`,
      statement_descriptor_suffix: "DEPOSIT",
      metadata: { rhedr_deposit: String(d.id), rhedr_sublease: String(s.id) },
    },
    metadata: { rhedr_deposit: String(d.id), rhedr_sublease: String(s.id) },
    expires_at: Math.floor(Date.now() / 1000) + 3600,
    success_url: chatUrl(s, `&deposit=paid`),
    cancel_url: chatUrl(s, `&deposit=back`),
  });
  const { error } = await admin.rpc("deposit_session_set", { p_id: d.id, p_session: session.id, p_url: session.url });
  if (error) throw new Error(error.message);
  return { url: session.url };
}

/* ---------- Stripe tells Rhedr what happened ---------- */
async function webhook(admin: SupabaseClient, req: Request) {
  const secret = Deno.env.get("STRIPE_WEBHOOK_SECRET");
  if (!secret) return json({ error: "Add the STRIPE_WEBHOOK_SECRET secret in Supabase first" }, 500);
  const raw = await req.text();
  let ev: Stripe.Event;
  try { ev = await stripe.webhooks.constructEventAsync(raw, req.headers.get("stripe-signature") ?? "", secret, undefined, crypto); }
  catch { return json({ error: "Bad signature" }, 400); }
  if ((ev.livemode ? "live" : "test") !== MODE) return json({ skipped: "other mode" });
  const o = ev.data.object as S;
  const did = Number(o.metadata?.rhedr_deposit ?? o.client_reference_id ?? 0);
  let out: unknown = "ignored";
  if (ev.type === "checkout.session.completed" || ev.type === "checkout.session.async_payment_succeeded") {
    if (!did) return json({ skipped: "not a Rhedr deposit" });
    const p = await pack(admin, null, did);
    // the amount Stripe took must be exactly the deposit, in dollars
    if (!p.d || o.amount_total !== p.d.amount * 100 || o.currency !== "usd") {
      await admin.rpc("deposit_error", { p_id: did, p_error: `Stripe amount ${o.amount_total} ${o.currency} doesn't match the deposit` });
      await emailAdmin(`Deposit D-${did}: amount mismatch`, `Stripe says ${o.amount_total} ${o.currency} for checkout ${o.id}. Look at it in Stripe before doing anything.`).catch(console.error);
      return json({ error: "amount mismatch" });
    }
    const settled = o.payment_status === "paid" || o.payment_status === "no_payment_required";
    const { data, error } = await admin.rpc("deposit_paid", { p_id: did, p_session: o.id, p_intent: o.payment_intent, p_settled: settled });
    if (error) throw new Error(error.message);
    out = data;
  } else if (ev.type === "checkout.session.async_payment_failed" || ev.type === "checkout.session.expired") {
    if (!did) return json({ skipped: "not a Rhedr deposit" });
    const { data, error } = await admin.rpc("deposit_unpaid", { p_id: did, p_session: o.id, p_failed: ev.type === "checkout.session.async_payment_failed" });
    if (error) throw new Error(error.message);
    out = data;
  } else if (ev.type === "charge.dispute.created") {
    const { data } = await admin.rpc("deposit_disputed", { p_intent: o.payment_intent });
    await emailAdmin(`Chargeback on a deposit${data ? ` (D-${data})` : ""}`,
      `The subtenant's bank opened a chargeback (${esc(o.reason)}, ${money((o.amount ?? 0) / 100)}). Rhedr's Stripe account covers chargebacks, so answer it in Stripe (Payments, Disputes) with the signed sublease and the chat. Dispute ${esc(o.id)}.`).catch(console.error);
    out = "dispute noted";
  }
  return json({ received: true, result: out });
}

/* ---------- paying out and refunding ---------- */
async function settle(admin: SupabaseClient, id: number) {
  if (BLOCKED) throw new Error(BLOCKED);
  const p = await pack(admin, null, id);
  const d = p.d;
  if (!d) return { skipped: "no such deposit" };
  if (!["releasing", "refunding"].includes(d.status)) return { skipped: d.status };
  if (d.mode !== MODE) return { skipped: `a ${d.mode} deposit, but the key is ${MODE}` };
  try {
    // 1. the refund part (refund all, or the part back in a split). reverse_transfer takes it back out of the
    //    poster's Stripe account, where it has been waiting.
    if (d.decision !== "release" && !d.refund_id) {
      const r = await stripe.refunds.create({
        payment_intent: d.payment_intent, amount: d.refund_amount * 100, reverse_transfer: true,
        metadata: { rhedr_deposit: String(d.id) },
      }, { idempotencyKey: `refund-dep-${d.id}` });
      const { error } = await admin.rpc("deposit_done", { p_id: d.id, p_kind: "refund", p_ref: r.id });
      if (error) throw new Error(error.message);
    }
    // 2. the payout part (release all, or the rest in a split): from the poster's Stripe account to their bank
    const out = d.amount - (d.decision === "release" ? 0 : d.refund_amount);
    if (out > 0 && !d.payout_id) {
      const bal = await stripe.balance.retrieve({}, { stripeAccount: d.poster_account });
      const avail = (bal.available ?? []).find((b) => b.currency === "usd")?.amount ?? 0;
      if (avail < out * 100) throw new Error(`Waiting for Stripe to clear the payment: ${money(avail / 100)} available of ${money(out)} (card payments take about 2 business days, bank payments longer). Rhedr tries again every hour.`);
      const po = await stripe.payouts.create({
        amount: out * 100, currency: "usd", description: `Rhedr deposit D-${d.id}`, statement_descriptor: "RHEDR DEPOSIT",
        metadata: { rhedr_deposit: String(d.id) },
      }, { stripeAccount: d.poster_account, idempotencyKey: `payout-dep-${d.id}` });
      const { error } = await admin.rpc("deposit_done", { p_id: d.id, p_kind: "payout", p_ref: po.id });
      if (error) throw new Error(error.message);
    }
    return { done: true };
  } catch (e) {
    await admin.rpc("deposit_error", { p_id: d.id, p_error: msg(e) });
    if ((d.tries ?? 0) === 23) await emailAdmin(`Deposit D-${d.id} is stuck`, `Rhedr has tried for a day to ${d.status === "releasing" ? "pay it out" : "refund it"}. Last error: ${esc(msg(e))}`).catch(console.error);
    return { error: msg(e) };
  }
}

/* ---------- emails to Boaz ---------- */
async function emailAdmin(subject: string, html: string) {
  const key = Deno.env.get("RESEND_API_KEY");
  if (!key) throw new Error("Add the RESEND_API_KEY secret in Supabase first");
  const res = await fetch("https://api.resend.com/emails", {
    method: "POST",
    headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
    body: JSON.stringify({ from: FROM, to: [ADMIN_EMAIL], subject, html: `<div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;line-height:1.5">${html}<p><a href="${SITE}/admin?deposits=1">Open Deposits in admin</a></p></div>`, tags: [{ name: "type", value: "deposit_admin" }] }),
  });
  if (!res.ok) throw new Error(`Resend ${res.status} ${(await res.text()).slice(0, 200)}`);
}

async function claimEmail(admin: SupabaseClient, id: number) {
  const p = await pack(admin, null, id);
  const d = p.d, s = p.s;
  if (!d || !s || d.status !== "claimed") return { skipped: "not claimed" };
  const why: Record<string, string> = { cant_move_in: "Couldn't move in", not_as_described: "Not as described", not_livable: "Not safe or livable", other: "Other" };
  await emailAdmin(`[${d.mode}] Move-in problem reported: deposit D-${d.id}, ${money(d.amount)}`,
    `<p><b>${esc(s.student_legal_name)}</b> (${esc(p.student_email)}) reported a problem moving into ${esc(place(s))}, subleased from <b>${esc(s.poster_legal_name)}</b> (${esc(p.poster_email)}).</p>
<p><b>${esc(why[d.claim_reason] ?? d.claim_reason)}:</b> "${esc(d.claim_text)}"</p>
<p>The ${money(d.amount)} deposit stays in Stripe until you decide: pay it out, refund all, or refund part. Read the chat first.</p>`);
  return { sent: true };
}

async function hourly(admin: SupabaseClient) {
  if (BLOCKED) return { skipped: BLOCKED };
  const { data, error } = await admin.rpc("deposits_tick");
  if (error) throw new Error(error.message);
  const ids = ((data ?? []) as (number | { deposits_tick: number })[]).map((x) => (typeof x === "number" ? x : x.deposits_tick));
  const report = { jobs: ids.length, results: [] as unknown[] };
  for (const id of ids) report.results.push({ id, ...(await settle(admin, id).catch((e) => ({ error: msg(e) }))) });
  return report;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });

  // Stripe
  if (req.headers.get("stripe-signature")) {
    if (BLOCKED) return json({ error: BLOCKED }, 503);
    try { return await webhook(admin, req); } catch (e) { return json({ error: msg(e) }, 500); }   // a 500 makes Stripe send it again
  }

  const body = await req.json().catch(() => ({}));

  // The database (or you, with the same key)
  const given = req.headers.get("x-rhedr-job");
  if (given != null) {
    const { data: job } = await admin.from("alert_job").select("secret").eq("id", 1).maybeSingle();
    if (!job?.secret || given.length !== job.secret.length || given !== job.secret) return json({ error: "Not allowed" }, 401);
    try {
      if (body?.settle) return json(await settle(admin, Number(body.settle)));
      if (body?.claim) return json(await claimEmail(admin, Number(body.claim)));
      return json(await hourly(admin));
    } catch (e) {
      return json({ error: msg(e) }, 500);
    }
  }

  // A signed-in student on the Sublets page
  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  const { data: u } = token ? await admin.auth.getUser(token) : { data: { user: null } };
  if (!u?.user) return json({ error: "Sign in first" }, 401);
  if (BLOCKED) return json({ error: "Deposit protection isn't switched on yet. Try again soon." });
  try {
    if (body?.action === "onboard") return json(await onboard(admin, u.user.id, Number(body.sublease)));
    if (body?.action === "onboard_check") return json(await onboardCheck(admin, u.user.id, Number(body.sublease)));
    if (body?.action === "checkout") return json(await checkout(admin, u.user.id, Number(body.deposit)));
    return json({ error: "Unknown action" }, 400);
  } catch (e) {
    if (e instanceof Say) return json({ error: e.message });
    console.error(e);
    return json({ error: "Stripe didn't answer as expected. Try again in a minute, or write to support@rhedr.com." });
  }
});
