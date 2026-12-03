// t85/v3.2/db-assert.ts: the database identity check shared-skills-off.sh runs INSIDE its one-off container before
// the write (card t_6c89c371; the same database checks embed-preflight.ts makes before the key is read).
//   GBRAIN_DATABASE_URL is set and DATABASE_URL is not; current_database() = EXPECT_DB; its OID = EXPECT_OID.
// Prints one line and DBASSERT=ok, or DBASSERT=refused <why> and exits 3.
import postgres from "/app/vendor/postgres/src/index.js";   // the app's own vendored client (package.json "#postgres")

function refuse(why: string): never { console.log(`DBASSERT=refused ${why}`); process.exit(3); }
const E = (k: string) => { const v = process.env[k]; if (!v) refuse(`${k} unset`); return v!; };

const url = E("GBRAIN_DATABASE_URL");
if (process.env.DATABASE_URL) refuse("DATABASE_URL is set: only GBRAIN_DATABASE_URL may name the database");
const wantDb = E("EXPECT_DB"), wantOid = E("EXPECT_OID");
const sql = postgres(url, { max: 1, connect_timeout: 10, onnotice: () => {} });
try {
  const [r] = await sql`select current_database() as db,
      (select oid::text from pg_database where datname = current_database()) as oid,
      (select value from config where key = 'version') as ver`;
  console.log(`database current_database=${r.db} oid=${r.oid} version=${r.ver}`);
  if (r.db !== wantDb) refuse(`current_database() is ${r.db}, expected ${wantDb}`);
  if (r.oid !== wantOid) refuse(`database ${r.db} has oid ${r.oid}, expected ${wantOid}`);
} catch (e) {
  refuse(`database check failed: ${e instanceof Error ? e.message : String(e)}`);
} finally {
  await sql.end({ timeout: 5 });
}
console.log("DBASSERT=ok");
