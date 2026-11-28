/* Rhedr: shows a sublease's text (from the database, public.sublease_text in supabase/subleases.sql) as HTML.
   Used by the Sublets page and the landlord page.
   demoText() is a copy of public.sublease_text for demo mode only (no database). The real text always comes from
   the database. tests/sublease-text.test.js checks the two match. */
(function(){
"use strict";
const esc=s=>String(s??"").replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));

// "# " title, "## " heading, "! " highlighted notice, "Rhedr agreement R-..." small print, anything else a paragraph
function render(text){
  return String(text||"").split("\n").map(l=>
    l.startsWith("# ")?`<h3 class="sl-title">${esc(l.slice(2))}</h3>`:
    l.startsWith("## ")?`<h4>${esc(l.slice(3))}</h4>`:
    l.startsWith("! ")?`<p class="sl-draft">${esc(l.slice(2))}</p>`:
    l.startsWith("Rhedr agreement R-")?`<p class="sl-meta">${esc(l)}</p>`:
    l.trim()?`<p>${esc(l)}</p>`:"").join("")}

/* ---------- demo mode copy of public.sublease_text ---------- */
const MONTHS=["January","February","March","April","May","June","July","August","September","October","November","December"];
const day=d=>{if(!d)return null;const [y,m,dd]=String(d).slice(0,10).split("-").map(Number);return `${MONTHS[m-1]} ${dd}, ${y}`};
const money=n=>n==null||n===""?null:"$"+Math.trunc(Number(n)).toLocaleString("en-US");
const nth=n=>n+(n%100>=11&&n%100<=13?"th":n%10===1?"st":n%10===2?"nd":n%10===3?"rd":"th");
const clean=t=>{const x=String(t??"").replace(/\s+/g," ").replace(/^[#!\s-]+/,"").trim();return x||null};
function demoText(s){
  const pn=s.poster_legal_name||"[Sublessor's full legal name]",sn=s.student_legal_name||"[Subtenant's full legal name]";
  const place=(s.address||"[address]")+(clean(s.unit)?", Unit "+clean(s.unit):"");
  const sd=day(s.start_date)||"[start date]",ed=day(s.end_date)||"[end date]",rent=money(s.rent)||"[monthly rent]";
  const ll=s.landlord_name||"[landlord or property manager]";
  const extra=String(s.extra_terms||"").replace(/\r/g,"").replace(/(^|\n)[#!\s]+/g,"$1").replace(/\n{2,}/g,"\n").replace(/^[ \n\t]+|[ \n\t]+$/g,"")||"None.";
  const L=["# Sublease Agreement"];
  if(!s.template_reviewed)L.push("! DRAFT TEMPLATE, PENDING LAWYER REVIEW. Rhedr's sublease template has not been reviewed by a lawyer yet. It is offered as a convenience and is not legal advice. Read it carefully before signing, and ask a lawyer if you are unsure about anything in it.");
  L.push(`Rhedr agreement R-${s.id} · Template ${s.template}`,
  "## 1. The parties",
  `This sublease agreement (the "Agreement") is between ${pn} (the "Sublessor"), who rents the place below from the Landlord, and ${sn} (the "Subtenant"). Each of them confirms they are at least 18 years old.`,
  "## 2. The place",
  `${s.space==="unit"?"The whole unit at ":"A private bedroom at, and shared use of the common areas of, "}${place} (the "Premises"). The Premises are ${s.furnished?"furnished":"unfurnished"}, as they were when the Subtenant last saw them or as shown in the Rhedr listing.`,
  "## 3. The master lease and the landlord's consent",
  `The Sublessor rents the Premises from ${ll} (the "Landlord") under a lease (the "Master Lease"). This Agreement takes effect only once the Landlord consents to it in writing. Consent given through Rhedr's approval link counts as written consent. If the Landlord declines, or has not consented by the Start Date, this Agreement is cancelled, the Subtenant does not move in, and the Sublessor returns any money the Subtenant paid under it within 10 days.`,
  `Before the Start Date, the Sublessor gives the Subtenant a copy of the Master Lease (the Sublessor may black out their own financial and personal details). During the Term, the Subtenant follows the Master Lease's rules for the Premises as if they were the tenant, except for paying the Landlord. If this Agreement and the Master Lease disagree, the Master Lease controls as between the Landlord and either party.`,
  "## 4. The term",
  `The sublease starts on ${sd} (the "Start Date") and ends on ${ed} (the "End Date"); together, the "Term". The Subtenant moves out and returns all keys by 11:59 p.m. on the End Date. There is no right to stay longer or to renew unless both parties, and the Landlord where the Master Lease requires it, agree in writing.`,
  "## 5. Rent",
  `The Subtenant pays the Sublessor ${rent} per month, due on the ${nth(s.rent_due_day||1)} day of each month. The first payment is due on or before the Start Date. For a month the Term only partly covers, rent is the monthly rent divided by the number of days in that month, times the number of days of the Term in that month. Whoever receives a payment gives a written receipt on request (a payment app record counts). The Sublessor stays responsible for paying the Landlord everything due under the Master Lease.`,
  "## 6. Security deposit",
  (s.deposit??1)==0?"There is no security deposit.":`The Subtenant pays the Sublessor a security deposit of ${money(s.deposit)||"[deposit]"} on or before the Start Date. Within 30 days after the End Date and the return of the keys, the Sublessor returns the deposit, minus only unpaid rent and the reasonable cost of repairing damage the Subtenant or their guests caused beyond normal wear and tear, together with a written list of any deductions.`,
  "## 7. Utilities",
  (s.utilities_included?"The rent includes utilities.":"The rent does not include utilities.")+(clean(s.utilities_note)?" Details: "+clean(s.utilities_note):""),
  "## 8. Move-in condition and care of the Premises",
  "Within 3 days after the Start Date, the Subtenant may send the Sublessor written notes and photos of any damage already there; the Subtenant is not charged for those items. The Subtenant keeps the Premises clean and in the same condition, except for normal wear and tear, and reports needed repairs promptly. The Sublessor passes repair requests on to the Landlord.",
  "## 9. Use of the Premises",
  "The Subtenant uses the Premises only as a home, follows the law and the building's rules, and does not sublet again, assign this Agreement, add occupants or keep pets without the Sublessor's written okay (and the Landlord's, where the Master Lease requires it).",
  "## 10. Keys and access",
  "The Sublessor provides keys and any access cards on or before the Start Date, once the Landlord has consented. The Landlord may enter the Premises as the Master Lease allows.",
  "## 11. The Sublessor's promises",
  "The Sublessor promises that the Master Lease is in effect and runs at least through the End Date, that they are not behind on rent to the Landlord, and that they will promptly pass on to the Subtenant any notice from the Landlord about the Premises. If the Master Lease ends early for a reason that is not the Subtenant's fault, the Sublessor refunds the rent paid for days after it ends, and the deposit as in section 6.",
  "## 12. Ending early",
  "This Agreement can end early only by a written agreement signed by both parties (and approved by the Landlord where the Master Lease requires it), or as the Master Lease or the law allows.",
  "## 13. Responsibility and insurance",
  "Each party is responsible for their own actions and their guests' actions. The Subtenant is encouraged to get renter's insurance; the Sublessor's and the Landlord's insurance may not cover the Subtenant's belongings.",
  "## 14. Additional terms",
  extra,
  "## 15. General",
  "This Agreement, together with the Master Lease where it applies, is the whole agreement between the parties about the sublease. Changes must be in writing and signed by both parties. Pennsylvania law governs this Agreement. If any part of it cannot be enforced, the rest still applies.",
  "## 16. Signing electronically",
  "The parties agree to sign this Agreement electronically. Typing their full name and checking the consent box on Rhedr has the same effect as a handwritten signature. Rhedr records the date, time, internet address and device of each signature, and emails each party a signed copy.",
  "## 17. Rhedr's role",
  "Rhedr (rhedr.com) provides this form and records the signatures and the Landlord's answer. Rhedr is not a party to this Agreement, is not a landlord, agent or broker, does not inspect the Premises or check the Master Lease, and does not hold rent or deposits. The parties pay each other directly.",
  "## Signatures",
  "Sublessor: "+pn,
  "Subtenant: "+sn);
  return L.join("\n")}

const api={render,demoText};
if(typeof module!=="undefined"&&module.exports)module.exports=api;else window.RhedrSublease=api;
})();
