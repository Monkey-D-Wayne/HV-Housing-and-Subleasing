/* Rhedr: the landlord's page (rhedr.com/landlord?t=...). The link in the landlord's email carries a private key (t)
   that works for one sublease only. No account needed. The database checks the key on every call
   (public.landlord_view and public.landlord_decide in supabase/subleases.sql). */
(function(){
"use strict";
const CFG=window.RHEDR_CONFIG||{};
const SUPABASE_JS="https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.119.0/dist/umd/supabase.js";
const $=s=>document.querySelector(s);
const esc=s=>String(s??"").replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
const fmt=n=>n==null?"":"$"+Number(n).toLocaleString("en-US");
const day=s=>s?new Date(s+"T12:00:00").toLocaleDateString("en-US",{month:"long",day:"numeric",year:"numeric"}):"";
const when=s=>s?new Date(s).toLocaleString("en-US",{month:"short",day:"numeric",year:"numeric",hour:"numeric",minute:"2-digit"}):"";
function toast(m){const t=$("#toast");t.textContent=m;t.classList.add("on");clearTimeout(t._h);t._h=setTimeout(()=>t.classList.remove("on"),4200)}
function load(src){return new Promise((ok,no)=>{const s=document.createElement("script");s.src=src;s.onload=ok;s.onerror=()=>no(new Error("Couldn't load the page. Check your connection and reload."));document.head.appendChild(s)})}
// the key comes from the link; it's also kept for this browser tab so a reload still works after it leaves the address bar
const TOKEN=(()=>{const t=new URLSearchParams(location.search).get("t");try{if(t)sessionStorage.setItem("rhedr-landlord",t);return t||sessionStorage.getItem("rhedr-landlord")||""}catch(e){return t||""}})();
let sb;

async function start(){
  if(!/^[0-9a-f-]{36}$/i.test(TOKEN)){$("#app").innerHTML=`<div class="card2"><h1>This link isn't complete</h1><p class="lead">Open the link from Rhedr's email again, or copy the whole link into your browser. Questions: <a href="mailto:support@rhedr.com">support@rhedr.com</a>.</p></div>`;return}
  if(!CFG.supabaseUrl||!CFG.supabaseKey){$("#app").innerHTML=`<p class="err">Rhedr isn't connected yet.</p>`;return}
  await load(SUPABASE_JS);
  sb=window.supabase.createClient(CFG.supabaseUrl,CFG.supabaseKey,{auth:{persistSession:false,autoRefreshToken:false}});
  // keep the private key out of the address bar (and so out of screenshots and browser history)
  try{history.replaceState(null,"",location.pathname)}catch(e){}
  await show();
}
async function show(){
  const {data:x,error}=await sb.rpc("landlord_view",{p_token:TOKEN});
  if(error){$("#app").innerHTML=`<p class="err">${esc(error.message)}</p>`;return}
  if(!x){$("#app").innerHTML=`<div class="card2"><h1>This link no longer works</h1><p class="lead">The students may have sent a newer link. Check your latest email from Rhedr, or write to <a href="mailto:support@rhedr.com">support@rhedr.com</a>.</p></div>`;return}
  const pending=x.landlord_status==="pending";
  $("#app").innerHTML=`
  <div class="card2"><h1>${pending?"Approve this sublease?":x.landlord_status==="approved"?"You approved this sublease":"You declined this sublease"}</h1>
    <p class="lead">${esc(x.poster_name)}, who rents this place from ${esc(x.landlord_name)}, and ${esc(x.student_name)} signed a sublease on Rhedr. ${pending?"It only takes effect if the landlord approves it.":x.landlord_status==="approved"?"The landlord approved it, so it's in effect.":"The landlord declined it, so it's cancelled under section 3."}</p></div>
  <div class="card2 facts">
    <div><span>Place</span><b>${esc(x.address)}${x.unit?", Unit "+esc(x.unit):""}</b></div>
    <div><span>What's sublet</span><b>${x.space==="unit"?"The whole unit":"A private bedroom"}</b></div>
    <div><span>Dates</span><b>${day(x.start_date)} to ${day(x.end_date)}</b></div>
    <div><span>Rent</span><b>${fmt(x.rent)} a month</b></div>
    <div><span>Current tenant (Sublessor)</span><b>${esc(x.poster_name)}</b></div>
    <div><span>Subtenant</span><b>${esc(x.student_name)}</b></div>
    <div><span>Both signed</span><b>${when(x.signed_at)}</b></div>
  </div>
  ${pending?`<form class="card2 stack" id="decide">
    <h2 style="margin:0;font-size:18px">Your answer</h2>
    <div class="choice"><label><input type="radio" name="a" value="1" required><span>Approve<small>The sublease takes effect. Your tenant stays responsible to you under their lease.</small></span></label>
      <label><input type="radio" name="a" value="0"><span>Decline<small>The sublease is cancelled, and the subtenant doesn't move in.</small></span></label></div>
    <label>Your name<input name="n" maxlength="100" autocomplete="name" required placeholder="e.g. Pat Rivera, leasing manager"></label>
    <label><span>Note to both students <small>(optional, e.g. "please also sign our sublease form" or a reason)</small></span><textarea name="note" rows="3" maxlength="1000"></textarea></label>
    <label class="chkline"><input type="checkbox" name="me" required><span>I'm the landlord or property manager for this place, or I'm allowed to answer for them.</span></label>
    <button class="btn primary big">Send my answer</button>
    <p class="fine">Rhedr records your answer with the time and your internet address, adds it to the agreement, and emails both students. Rhedr is not a party to the sublease and doesn't hold any money.</p></form>`
  :`<div class="ans ${esc(x.landlord_status)}"><b>${x.landlord_status==="approved"?"Approved":"Declined"} by ${esc(x.decider)} on ${when(x.decided_at)}</b>${x.note?`Note: "${esc(x.note)}"`:""}<div class="fine" style="margin-top:6px">Both students were emailed. To change your answer, write to <a href="mailto:support@rhedr.com">support@rhedr.com</a>.</div></div>`}
  <div class="card2 stack"><div style="display:flex;justify-content:space-between;align-items:center;gap:10px;flex-wrap:wrap"><h2 style="margin:0;font-size:18px">The signed sublease</h2><button class="btn" id="pdf">Download PDF</button></div>
    <div class="agreement">${window.RhedrSublease.render(x.text)}</div>
    <p class="fine">Document fingerprint (SHA-256): ${esc(x.signed_hash)}</p></div>
  <p class="fine">Questions, or you don't manage this property? Write to <a href="mailto:support@rhedr.com">support@rhedr.com</a>. Rhedr is a sublet site for Penn State students in State College, PA, and is not affiliated with Penn State.</p>`;
  $("#pdf").onclick=async e=>{const b=e.target;b.disabled=true;
    try{const {data,error}=await sb.functions.invoke("subleases",{body:{landlord_pdf:TOKEN}});if(error)throw error;if(data?.error)throw new Error(data.error);location.href=data.url}
    catch(x){toast(x.message||"Couldn't get the PDF. It's also attached to Rhedr's email.")}finally{b.disabled=false}};
  const f=$("#decide");if(f)f.onsubmit=async e=>{e.preventDefault();const b=f.querySelector("button");b.disabled=true;
    const {error}=await sb.rpc("landlord_decide",{p_token:TOKEN,p_approve:f.a.value==="1",p_name:f.n.value,p_note:f.note.value||null});
    if(error){toast(error.message);b.disabled=false;return}
    toast("Thanks. Both students were emailed.");window.scrollTo(0,0);show()};
}
start().catch(e=>{$("#app").innerHTML=`<p class="err">${esc(e.message)}</p>`});
})();
