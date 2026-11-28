// Checks that the demo-mode copy of the sublease text (sublease-view.js, demoText) matches the database's
// public.sublease_text (supabase/subleases.sql) for the cases in sublease-text-cases.json.
// Run: node tests/sublease-text.test.js
// When you change the wording in subleases.sql, change demoText the same way, then remake the cases file from a
// Postgres that has subleases.sql loaded (see tests/README.md).
const {demoText}=require("../sublease-view.js");
const cases=require("./sublease-text-cases.json");
let bad=0;
for(const c of cases){const got=demoText(c.row);
  if(got!==c.text){bad++;const a=got.split("\n"),b=c.text.split("\n");const i=a.findIndex((l,k)=>l!==b[k]);
    console.log(`R-${c.row.id}: differs at line ${i+1}\n  demo: ${JSON.stringify(a[i])}\n  sql:  ${JSON.stringify(b[i])}`)}}
console.log(bad?`${bad} of ${cases.length} differ`:`All ${cases.length} sublease texts match`);
process.exit(bad?1:0);
