/* Rhedr: search for places to live (Penn State map and Sublets page).
   Every word you type must match the start of a word in the place's name, street, landlord or type, in any order.
   Case, accents and punctuation don't matter ("W. College Ave." = "w college ave"), short and long street words
   match each other ("avenue" = "ave", "west" = "w"), a plural finds the singular, and filler words like "the" or
   "at" are skipped. A single letter followed by more words must be a whole word ("w college" = West College). public.search_match in supabase/setup.sql has the same rules for sublet alerts:
   change both together and run node tests/search.test.js. */
(function(root){
"use strict";
const ACC="áàâäãåāéèêëēíìîïīóòôöõøōúùûüūñçýÿ",PLAIN="aaaaaaaeeeeeiiiiioooooooouuuuuncyy";
const SYN=[["ave","avenue"],["st","street"],["dr","drive"],["rd","road"],["blvd","boulevard"],["ln","lane"],["pkwy","parkway"],
  ["ct","court"],["pl","place"],["ter","terrace"],["cir","circle"],["hwy","highway"],["sq","square"],["mt","mount"],
  ["n","north"],["s","south"],["e","east"],["w","west"],["apt","apartment"],["apts","apartments"],["bldg","building"],
  ["townhouse","townhome"],["townhouses","townhomes"],["psu","penn"]];
const ALT={};SYN.forEach(([a,b])=>{(ALT[a]=ALT[a]||[]).push(b);(ALT[b]=ALT[b]||[]).push(a)});
const STOP=new Set(["the","a","an","at","on","of","in","and","near","by"]);
function norm(s){
  let t=String(s??"").toLowerCase(),o="";
  for(const c of t){const k=ACC.indexOf(c);o+=k<0?c:PLAIN[k]}
  return o.replace(/['’‘`]/g,"").replace(/&/g," and ").replace(/[^a-z0-9]+/g," ").trim();
}
const words=s=>{const n=norm(s);return n?n.split(" "):[]};
/* what a place can be found by; build once per place */
function index(text){
  const w=words(text),h=new Set(w);
  w.forEach(x=>(ALT[x]||[]).forEach(y=>h.add(y)));
  const spans=w.map((_,i)=>w.slice(i).join(""));   // "co.space" is found by "cospace"
  return {h:[...h],spans};
}
function tokens(q){const t=words(q),k=t.filter(x=>!STOP.has(x));return k.length?k:t}
/* compile what was typed; returns null when there is nothing to search for */
function compile(q){
  const t=tokens(q);if(!t.length)return null;
  // a single letter you've finished typing ("w college") must be a whole word, like W for West
  return idx=>t.every((x,i)=>x.length===1&&i<t.length-1?idx.h.includes(x):idx.h.some(h=>h.startsWith(x))
    ||(x.length>3&&x.endsWith("s")&&idx.h.some(h=>h.startsWith(x.slice(0,-1))))
    ||(x.length>4&&x.endsWith("es")&&idx.h.some(h=>h.startsWith(x.slice(0,-2))))
    ||(x.length>=4&&idx.spans.some(s=>s.startsWith(x))));
}
function matches(q,text){const m=compile(q);return !m||m(index(text))}
const API={norm,words,index,compile,matches};
if(typeof module!=="undefined"&&module.exports)module.exports=API;else root.RhedrSearch=API;
})(this);
