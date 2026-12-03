// t85/v3.2/embed-preflight.ts: the checks embed-launch.sh runs INSIDE the embed container before the key is read
// (card t_d6ce2b68, fix 1). Runs with the image's own app (/app) and its own config resolution, so what it checks is
// what `gbrain embed` will use. No key is in the environment when this runs (the launcher exports it afterwards).
//   1. database: GBRAIN_DATABASE_URL is set (the variable gbrain honours above every other source), DATABASE_URL is
//      not; current_database() = EXPECT_DB; that database's OID = EXPECT_OID; schema version = EXPECT_VERSION.
//   2. endpoint: the embedding model is openai:*; the OpenAI base URL gbrain resolves (env OPENAI_BASE_URL, else the
//      file-plane provider_base_urls.openai, else the recipe default) = EXPECT_ENDPOINT; no DB-plane config row names
//      another base URL.
// Prints one line per check and PREFLIGHT=ok, or PREFLIGHT=refused <why> and exits 3.
import postgres from "/app/vendor/postgres/src/index.js";   // the app's own vendored client (package.json "#postgres")
import { readFileSync } from "fs";
import { loadConfig } from "/app/src/core/config.ts";
import { buildGatewayConfig } from "/app/src/core/ai/build-gateway-config.ts";
import { resolveNativeBaseUrl } from "/app/src/core/ai/gateway.ts";

const E = (k: string) => { const v = process.env[k]; if (!v) refuse(`${k} unset`); return v!; };
function refuse(why: string): never { console.log(`PREFLIGHT=refused ${why}`); process.exit(3); }
const norm = (u: string) => u.trim().replace(/\/+$/, "");
const DEFAULT_OPENAI = "https://api.openai.com/v1";

const url = E("GBRAIN_DATABASE_URL");
if (process.env.DATABASE_URL) refuse("DATABASE_URL is set: only GBRAIN_DATABASE_URL may name the database");
if (process.env.OPENAI_API_KEY) refuse("OPENAI_API_KEY is already in the environment before the preflight");
const wantDb = E("EXPECT_DB"), wantOid = E("EXPECT_OID"), wantVer = E("EXPECT_VERSION"), wantEp = norm(E("EXPECT_ENDPOINT"));

const sql = postgres(url, { max: 1, connect_timeout: 10, onnotice: () => {} });
try {
  const [r] = await sql`select current_database() as db,
      (select oid::text from pg_database where datname = current_database()) as oid,
      (select value from config where key = 'version') as ver`;
  console.log(`database current_database=${r.db} oid=${r.oid} version=${r.ver}`);
  if (r.db !== wantDb) refuse(`current_database() is ${r.db}, expected ${wantDb}`);
  if (r.oid !== wantOid) refuse(`database ${r.db} has oid ${r.oid}, expected ${wantOid}`);
  if (r.ver !== wantVer) refuse(`schema version ${r.ver}, expected ${wantVer}`);
  const rows = await sql`select key, value from config where key ilike '%base_url%' or key ilike '%openai%'`;
  for (const row of rows) {
    const v = String(row.value ?? "");
    console.log(`db-plane config ${row.key}=${v.slice(0, 120)}`);
    if (/^https?:\/\//.test(v.trim()) && norm(v) !== wantEp) refuse(`DB-plane config ${row.key} names ${v.trim()}`);
  }
} catch (e) {
  refuse(`database check failed: ${e instanceof Error ? e.message : String(e)}`);
} finally {
  await sql.end({ timeout: 5 });
}

const cfg = loadConfig() as any;
if (!cfg) refuse("no gbrain config (config.json not in GBRAIN_HOME)");
// the raw file must not name a database, and the URL gbrain's own config resolution ends with must be ours
const raw = JSON.parse(readFileSync(`${E("GBRAIN_HOME")}/.gbrain/config.json`, "utf8"));
if (raw.database_url) refuse("config.json carries database_url: GBRAIN_DATABASE_URL must be the only source");
if (cfg.database_url !== url) refuse("gbrain's config resolution does not end at GBRAIN_DATABASE_URL");
console.log("database_url source=env:GBRAIN_DATABASE_URL (config.json names none)");
const model = String(cfg.embedding_model ?? "");
if (!model.startsWith("openai:")) refuse(`embedding_model is ${model || "unset"}, expected openai:*`);
const ep = norm(resolveNativeBaseUrl("openai", buildGatewayConfig(cfg)) ?? DEFAULT_OPENAI);
console.log(`endpoint model=${model} openai_base_url=${ep} (env OPENAI_BASE_URL=${process.env.OPENAI_BASE_URL ? "set" : "unset"}, file provider_base_urls.openai=${cfg.provider_base_urls?.openai ? "set" : "unset"})`);
if (ep !== wantEp) refuse(`the OpenAI endpoint resolves to ${ep}, expected ${wantEp}`);
console.log("PREFLIGHT=ok");
