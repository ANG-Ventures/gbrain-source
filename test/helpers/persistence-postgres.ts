import postgres from '#postgres'
import { randomUUID } from 'node:crypto';
import { PostgresEngine } from '../../src/core/postgres-engine.ts';
import { getEmbeddingDimensions, getEmbeddingModel } from '../../src/core/ai/gateway.ts';
import { assertSafeE2eDatabaseUrl } from './db-guard.ts';
import { LEGACY_EMBEDDING_CONFIG } from './legacy-embedding-config.ts';

/** Every value a fresh install generates, regenerated: a clone is its own brain, never a copy of another test's. */
const NEW_BRAIN_IDENTITY = `SET LOCAL session_replication_role = replica;
UPDATE persistence_brain SET brain_id = DEFAULT, writer_version_cutoff = now();
UPDATE shared_skill_state SET token_secret = DEFAULT, serving_epoch = DEFAULT;
UPDATE sources SET incarnation = DEFAULT, created_at = DEFAULT;
UPDATE trust_policy_state SET bumped_at = DEFAULT;
UPDATE config SET value = to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"') WHERE key = 'trust.backfill_completed_at';
UPDATE op_checkpoints SET completed_keys = jsonb_build_array(jsonb_build_object('cutoff', now()::text)), updated_at = DEFAULT WHERE op = 'managed-connector-migration' AND fingerprint = 'v2-cutoff'`;

/** The stress runner's migrated database (scripts/stress/run.ts), when a fresh brain here would have exactly its shape. */
function primedBrain(databaseUrl: string): string | undefined {
  const { GBRAIN_TEST_PRIMED_BRAIN: primed, GBRAIN_FTS_LANGUAGE: language, GBRAIN_MIGRATE_VERBOSE: verbose } = process.env;
  if (!primed || language || verbose) return undefined;
  const [target, source] = [new URL(databaseUrl), new URL(primed)], name = source.pathname.slice(1);
  if (target.host !== source.host || target.username !== source.username || !/^gbrain_stress_\w+_brain_test$/.test(name)) return undefined;
  try { return getEmbeddingModel() === LEGACY_EMBEDDING_CONFIG.embedding_model && getEmbeddingDimensions() === LEGACY_EMBEDDING_CONFIG.embedding_dimensions ? name : undefined; }
  catch { return undefined; }
}

/**
 * Permanent receipt IDs deliberately survive source deletion; use a fresh test brain.
 * Under the stress runner the brain is cloned from one migrated database and given its own identity (GBRAIN_STRESS_LEGACY_SETUP=1 migrates each).
 * `collation: 'C'` creates it with code-point text order (LC_COLLATE 'C') whatever the server's default collation is.
 */
export async function isolatedPersistencePostgres(databaseUrl:string, connectionStyle:'instance'|'module'='instance', poolSize=4, opts:{collation?:'C'}={}):Promise<{engine:PostgresEngine;databaseUrl:string;close:()=>Promise<void>}> {
  assertSafeE2eDatabaseUrl(databaseUrl);
  const database=`gbrain_test_persistence_${randomUUID().replace(/-/g,'')}`;
  const admin=postgres(databaseUrl,{max:1,prepare:false});
  const primed=opts.collation?undefined:primedBrain(databaseUrl);
  await admin.unsafe(primed ? `CREATE DATABASE ${database} TEMPLATE ${primed}` : opts.collation==='C' ? `CREATE DATABASE ${database} TEMPLATE template0 ENCODING 'UTF8' LC_COLLATE 'C'` : `CREATE DATABASE ${database}`);
  const url=new URL(databaseUrl);url.pathname=`/${database}`;
  const engine=new PostgresEngine();
  const close=async()=>{await engine.disconnect();await admin.unsafe(`DROP DATABASE ${database} WITH (FORCE)`);await admin.end();};
  try {await engine.connect({database_url:url.toString(),poolSize:connectionStyle==='module'?undefined:poolSize});
    const [at]=await engine.sql.unsafe('SELECT current_database() AS db');
    if(at?.db!==database)throw new Error(`refusing to write a test schema to "${at?.db}": expected ${database}`);
    if(primed)await engine.sql.unsafe(NEW_BRAIN_IDENTITY);await engine.initSchema({ifNeeded:!!primed});return{engine,databaseUrl:url.toString(),close};}
  catch(error){await close();throw error;}
}

/** A fresh database in `encoding` with the C locale, no schema applied; `close` drops it. */
export async function encodedPostgres(databaseUrl:string, encoding:'UTF8'|'SQL_ASCII'|'LATIN1'):Promise<{engine:PostgresEngine;close:()=>Promise<void>}> {
  assertSafeE2eDatabaseUrl(databaseUrl);
  const database=`gbrain_test_encoding_${encoding.toLowerCase()}_${randomUUID().replace(/-/g,'')}`;
  const admin=postgres(databaseUrl,{max:1,prepare:false});
  await admin.unsafe(`CREATE DATABASE ${database} TEMPLATE template0 ENCODING '${encoding}' LC_COLLATE 'C' LC_CTYPE 'C'`);
  const url=new URL(databaseUrl);url.pathname=`/${database}`;
  const engine=new PostgresEngine();
  const close=async()=>{await engine.disconnect();await admin.unsafe(`DROP DATABASE ${database} WITH (FORCE)`);await admin.end();};
  try {await engine.connect({database_url:url.toString(),poolSize:4});return{engine,close};}
  catch(error){await close();throw error;}
}

/**
 * One migrated template per test file: each clone (CREATE DATABASE ... TEMPLATE) is its own fresh brain,
 * so permanent receipt IDs never cross tests, without re-running every migration per test.
 */
export async function persistencePostgresTemplate(databaseUrl:string, poolSize=4, prepare?:(engine:PostgresEngine)=>Promise<void>):Promise<{clone:()=>Promise<{engine:PostgresEngine;close:()=>Promise<void>}>;dispose:()=>Promise<void>}> {
  const template=await isolatedPersistencePostgres(databaseUrl);
  try { await prepare?.(template.engine); } catch (error) { await template.close(); throw error; }
  await template.engine.disconnect();
  const name=new URL(template.databaseUrl).pathname.slice(1);
  const admin=postgres(databaseUrl,{max:1,prepare:false});
  let clones=0;
  return {
    clone:async()=>{
      const database=`${name}_${clones++}`;
      await admin.unsafe(`CREATE DATABASE ${database} TEMPLATE ${name}`);
      const url=new URL(databaseUrl);url.pathname=`/${database}`;
      const engine=new PostgresEngine();
      const close=async()=>{await engine.disconnect();await admin.unsafe(`DROP DATABASE ${database} WITH (FORCE)`);};
      try {await engine.connect({database_url:url.toString(),poolSize});return{engine,close};}
      catch(error){await close();throw error;}
    },
    dispose:async()=>{await admin.end();await template.close();},
  };
}
