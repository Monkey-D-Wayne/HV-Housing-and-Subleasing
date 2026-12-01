// Checks the search box rules (search.js) against search-cases.json, and that the database's public.search_match
// (supabase/setup.sql, used for sublet alerts) gives the same answers.
// Run: node tests/search.test.js
// With the database: load setup.sql's search_norm and search_match into a Postgres, run
//   select public.search_match(c->>'text', c->>'q') from jsonb_array_elements('<search-cases.json>') c
// save the results as a JSON array of true/false and pass that file: node tests/search.test.js sql-out.json
const S=require("../search.js");
const cases=require("./search-cases.json");
const sql=process.argv[2]?require(require("path").resolve(process.argv[2])):null;
let bad=0;
cases.forEach((c,i)=>{const got=S.matches(c.q,c.text);
  if(got!==c.match){bad++;console.log(`case ${i}: "${c.q}" in "${c.text}" gave ${got}, expected ${c.match}`)}
  if(sql&&sql[i]!==got){bad++;console.log(`case ${i}: "${c.q}" in "${c.text}": database says ${sql[i]}, search.js says ${got}`)}});
console.log(bad?`${bad} problem(s) in ${cases.length} cases`:`All ${cases.length} search cases pass${sql?" in search.js and the database":""}`);
process.exit(bad?1:0);
