/**
 * scripts/stress/run.ts against a real PostgreSQL server: every database
 * iteration gets its own fresh database (CREATE DATABASE … TEMPLATE), a
 * gated arm that never connects fails, and owned databases are dropped after
 * the run and after Ctrl-C. Runs where DATABASE_URL names a test server
 * (test/postgres-unit-arms.txt, docs/TESTING.md#stress-gate).
 */
import { afterEach, describe, expect, test } from 'bun:test';
import { spawn, spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { connect as dial, createServer, type AddressInfo, type Socket } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import postgres from '#postgres';
import { withEnv } from '../helpers/with-env.ts';

const REPO = join(import.meta.dir, '..', '..');
const RUNNER = join(REPO, 'scripts', 'stress', 'run.ts');
const DB = process.env.DATABASE_URL;
const dirs: string[] = [];
afterEach(() => { for (const d of dirs.splice(0)) rmSync(d, { recursive: true, force: true }); });

function tree(files: Record<string, string>): string {
  const root = mkdtempSync(join(tmpdir(), 'gbrain-test-stress-pg-'));
  dirs.push(root);
  for (const [rel, body] of Object.entries(files)) { mkdirSync(join(root, rel, '..'), { recursive: true }); writeFileSync(join(root, rel), body); }
  return root;
}
const runnerEnv = (root: string, extra: Record<string, string> = {}) => {
  const env: Record<string, string | undefined> = { ...process.env, GBRAIN_STRESS_ROOT: root, GBRAIN_STRESS_ADMIN_URL: DB };
  // An exported opt-out would turn off the primed brain these tests are about; a test that wants it passes it in `extra`.
  delete env.DATABASE_URL; delete env.GBRAIN_STRESS_LEGACY_SETUP;
  Object.assign(env, extra);
  return env;
};
async function stressDatabases(tag: string): Promise<string[]> {
  const sql = postgres(DB!, { max: 1, onnotice: () => {} });
  try { return (await sql`SELECT datname FROM pg_database WHERE datname LIKE ${`gbrain_stress_${tag}%`}`).map(r => String(r.datname)); } finally { await sql.end({ timeout: 5 }); }
}
/**
 * A TCP proxy in front of the test server. `route` sees the database each connection asks for and returns the one it
 * gets (as a pooler can), or null to leave the client waiting; `before` runs before a statement is passed on and may
 * replace it with one of the same length.
 */
async function proxied<T>(opts: { route?: (database: string, client: Socket) => string | null; before?: (statement: string) => Promise<string | void> }, run: (url: string, databases: string[]) => Promise<T>): Promise<T> {
  const to = new URL(DB!), databases: string[] = [], sockets = new Set<Socket>();
  const server = createServer(client => {
    sockets.add(client); client.on('error', () => {}).on('close', () => sockets.delete(client));
    let head = Buffer.alloc(0), upstream: Socket | undefined, queue = Promise.resolve();
    client.on('data', (chunk: Buffer) => {
      if (upstream) { const out = upstream; queue = queue.then(async () => { const text = await opts.before?.(chunk.toString('latin1')); out.write(text ? Buffer.from(text, 'latin1') : chunk); }); return; }
      head = Buffer.concat([head, chunk]);
      if (head.length < 4 || head.length < head.readInt32BE(0)) return;
      const size = head.readInt32BE(0), fields = head.subarray(8, size).toString('latin1').split('\0'), at = fields.indexOf('database') + 1;
      databases.push(fields[at]!);
      const target = opts.route ? opts.route(fields[at]!, client) : fields[at]!;
      if (target === null) return;
      fields[at] = target;
      const body = Buffer.from(fields.join('\0'), 'latin1'), start = Buffer.alloc(8);
      start.writeInt32BE(body.length + 8, 0); head.copy(start, 4, 4, 8);
      upstream = dial(Number(to.port || 5432), to.hostname);
      sockets.add(upstream);
      upstream.on('error', () => client.destroy()).on('close', () => client.destroy());
      client.on('close', () => upstream!.destroy());
      upstream.write(Buffer.concat([start, body, head.subarray(size)]));
      upstream.pipe(client);
    });
  });
  await new Promise<void>(res => server.listen(0, '127.0.0.1', res));
  const url = new URL(DB!); url.hostname = '127.0.0.1'; url.port = String((server.address() as AddressInfo).port);
  try { return await run(url.toString(), databases); } finally { for (const x of sockets) x.destroy(); server.close(); }
}
/** Run the stress runner without blocking this process, which serves the proxy. */
async function runAsync(root: string, file: string, env: Record<string, string>, started?: (kill: (signal: NodeJS.Signals) => void) => void) {
  const child = spawn(process.execPath, [RUNNER, file, '--postgres', '--iterations', '1', '--out', join(root, 'out')], { env: runnerEnv(root, env), stdio: ['ignore', 'pipe', 'pipe'] });
  let text = '';
  for (const stream of [child.stdout, child.stderr]) stream.on('data', c => { text += c; });
  started?.(signal => child.kill(signal));
  const status = await new Promise<number | null>(res => child.on('close', res));
  return { status, text };
}
const isPrimed = (database: string) => /^gbrain_stress_\w+_brain_test$/.test(database);
/** A second disposable database holding one table, `keep`; `tables` lists what it holds afterwards. */
async function withCanary<T>(run: (name: string, tables: () => Promise<string[]>) => Promise<T>): Promise<T> {
  const name = `gbrain_stress_canary_${process.pid}_test`, admin = postgres(DB!, { max: 1, onnotice: () => {} });
  const url = new URL(DB!); url.pathname = `/${name}`;
  const query = async (text: string) => { const sql = postgres(url.toString(), { max: 1 }); try { return await sql.unsafe(text); } finally { await sql.end(); } };
  await admin.unsafe(`CREATE DATABASE ${name}`);
  try {
    await query('CREATE TABLE keep (id int)');
    return await run(name, async () => (await query("SELECT relname FROM pg_class WHERE relkind = 'r' AND relnamespace = 'public'::regnamespace")).map(x => String(x.relname)));
  } finally { await admin.unsafe(`DROP DATABASE IF EXISTS ${name} WITH (FORCE)`); await admin.end(); }
}
const connect = `import postgres from ${JSON.stringify(join(REPO, 'vendor/postgres/src/index.js'))};\nimport { appendFileSync } from 'node:fs';\n`;

describe.skipIf(!DB)('test:stress with a database', () => {
  test('each database iteration gets a fresh database, and every one is dropped afterwards', async () => {
    const root = tree({ 'test/arm.test.ts': `${connect}import { test, expect } from 'bun:test';\ntest.skipIf(!process.env.DATABASE_URL)('postgres arm', async () => {\n  const sql = postgres(process.env.DATABASE_URL!, { max: 1 });\n  const [{ db }] = await sql\`SELECT current_database() AS db\`;\n  await sql\`CREATE TABLE leftover (id int)\`;\n  await sql.end();\n  appendFileSync(process.env.STRESS_FIXTURE_LOG!, db + '\\n');\n  expect(db).toMatch(/^gbrain_stress_.*_test$/);\n});\n` });
    const log = join(root, 'dbs.txt');
    const r = spawnSync(process.execPath, [RUNNER, 'test/arm.test.ts', '--postgres', '--iterations', '3', '--out', join(root, 'out')], { encoding: 'utf8', env: runnerEnv(root, { STRESS_FIXTURE_LOG: log }), timeout: 180_000 });
    expect(r.status, `${r.stdout}\n${r.stderr}`).toBe(0);
    const names = readFileSync(log, 'utf8').trim().split('\n');
    expect(names).toHaveLength(3);
    expect(new Set(names).size).toBe(3);
    const manifest = JSON.parse(readFileSync(join(root, 'out', 'stress-manifest.json'), 'utf8'));
    expect(manifest.files[0]).toMatchObject({ profile: 'postgres-arm', env: 'database', arm: 'pglite+postgres', status: 'pass' });
    for (const it of manifest.files[0].iterations) expect(it.databaseActivity).toBeGreaterThan(0);
    const tag = /^gbrain_stress_(\d+_[0-9a-f]+)_i\d+_test$/.exec(names[0]!)![1]!;
    expect(await stressDatabases(tag)).toEqual([]);
    expect(readdirSync(join(root, '.context', 'test-stress', 'owned'))).toEqual([]);
  }, 200_000);

  test('a gated arm that never reaches its database fails the iteration', () => {
    const root = tree({ 'test/silent.test.ts': "import { test } from 'bun:test';\ntest.skipIf(!process.env.DATABASE_URL)('claims a postgres arm', () => {});\n" });
    const r = spawnSync(process.execPath, [RUNNER, 'test/silent.test.ts', '--postgres', '--iterations', '1', '--out', join(root, 'out')], { encoding: 'utf8', env: runnerEnv(root), timeout: 120_000 });
    expect(r.status, `${r.stdout}\n${r.stderr}`).toBe(1);
    expect(r.stdout).toContain('the PostgreSQL arm never connected');
  }, 150_000);

  test('a database file that skips every test for a prerequisite its owning lane supplies is not stressed, not a never-connected failure', () => {
    const root = tree({
      'test/needs-addon.test.ts': "import { test } from 'bun:test';\nconst HAVE_ADDON = false;\nif (!HAVE_ADDON && process.env.GBRAIN_TEST_REQUIRE_FIXTURE_ADDON === '1') throw new Error('missing addon');\ntest.skipIf(!HAVE_ADDON || !process.env.DATABASE_URL)('needs the addon and a database', () => {});\n",
      '.github/workflows/claims.yml': "jobs:\n  claims:\n    steps:\n      - name: run\n        run: bash scripts/run-with-receipt.sh fixture-lane x -- bun test test/needs-addon.test.ts\n        env:\n          GBRAIN_TEST_REQUIRE_FIXTURE_ADDON: '1'\n      - run: bun scripts/require-executed-tests.ts dir fixture-lane\n",
    });
    const r = spawnSync(process.execPath, [RUNNER, 'test/needs-addon.test.ts', '--postgres', '--iterations', '2', '--out', join(root, 'out')], { encoding: 'utf8', env: runnerEnv(root), timeout: 120_000 });
    expect(r.stdout).not.toContain('the PostgreSQL arm never connected');
    expect(r.status, `${r.stdout}\n${r.stderr}`).toBe(0);
    const manifest = JSON.parse(readFileSync(join(root, 'out', 'stress-manifest.json'), 'utf8'));
    const arm = manifest.files.find((f: { profile: string }) => f.profile === 'postgres-arm');
    expect(arm).toMatchObject({ env: 'database', status: 'not-stressed', reason: expect.stringContaining('.github/workflows/claims.yml supplies the prerequisite') });
    expect(arm.iterations).toHaveLength(1);
  }, 150_000);

  test('a platform skip rule does not excuse a database arm that never connected', () => {
    const root = tree({ 'test/gated.test.ts': "import { test } from 'bun:test';\nconst unix = process.platform !== 'win32';\ntest.skipIf(!unix || !!process.env.DATABASE_URL)('runs only without a database', () => {});\n" });
    const r = spawnSync(process.execPath, [RUNNER, 'test/gated.test.ts', '--postgres', '--iterations', '1', '--out', join(root, 'out')], { encoding: 'utf8', env: runnerEnv(root), timeout: 120_000 });
    expect(r.status, `${r.stdout}\n${r.stderr}`).toBe(1);
    expect(r.stdout).toContain('the PostgreSQL arm never connected');
    expect(r.stdout).not.toContain('platform-only tests');
  }, 150_000);

  test('a workflow that only mentions a database file does not excuse an arm that never connected', () => {
    const root = tree({
      'test/gated.test.ts': "import { test } from 'bun:test';\ntest.skipIf(!!process.env.DATABASE_URL)('runs only without a database', () => {});\n",
      '.github/workflows/heavy-tests.yml': "# test/gated.test.ts is mentioned here, but no step runs it\njobs: {}\n",
    });
    const r = spawnSync(process.execPath, [RUNNER, 'test/gated.test.ts', '--postgres', '--iterations', '1', '--out', join(root, 'out')], { encoding: 'utf8', env: runnerEnv(root), timeout: 120_000 });
    expect(r.status, `${r.stdout}\n${r.stderr}`).toBe(1);
    expect(r.stdout).toContain('the PostgreSQL arm never connected');
  }, 150_000);

  test('a database run that leaves no test report is not read as an owned all-skipped file', () => {
    const root = tree({
      'test/needs-addon.test.ts': "import { test } from 'bun:test';\nconst HAVE_ADDON = false;\nif (!HAVE_ADDON && process.env.GBRAIN_TEST_REQUIRE_FIXTURE_ADDON === '1') throw new Error('missing addon');\nif (process.env.DATABASE_URL) process.exit(0);\ntest.skipIf(!HAVE_ADDON || !process.env.DATABASE_URL)('needs the addon and a database', () => {});\n",
      '.github/workflows/claims.yml': "jobs:\n  claims:\n    steps:\n      - name: run\n        run: bash scripts/run-with-receipt.sh fixture-lane x -- bun test test/needs-addon.test.ts\n        env:\n          GBRAIN_TEST_REQUIRE_FIXTURE_ADDON: '1'\n      - run: bun scripts/require-executed-tests.ts dir fixture-lane\n",
    });
    const r = spawnSync(process.execPath, [RUNNER, 'test/needs-addon.test.ts', '--postgres', '--iterations', '1', '--out', join(root, 'out')], { encoding: 'utf8', env: runnerEnv(root), timeout: 120_000 });
    expect(r.status, `${r.stdout}\n${r.stderr}`).toBe(1);
    expect(r.stdout).toContain('the PostgreSQL arm never connected');
  }, 150_000);

  test('Ctrl-C stops the running file and drops every database the run created', async () => {
    const root = tree({ 'test/slow.test.ts': `${connect}import { test } from 'bun:test';\ntest.skipIf(!process.env.DATABASE_URL)('holds', async () => {\n  appendFileSync(process.env.STRESS_FIXTURE_LOG!, 'started\\n');\n  await new Promise(r => setTimeout(r, 60_000));\n}, 120_000);\n` });
    const log = join(root, 'started.txt');
    const child = spawn(process.execPath, [RUNNER, 'test/slow.test.ts', '--postgres', '--iterations', '1', '--out', join(root, 'out')], { env: runnerEnv(root, { STRESS_FIXTURE_LOG: log }), stdio: 'ignore' });
    const exited = new Promise<number | null>(res => child.on('exit', code => res(code)));
    const deadline = Date.now() + 60_000;
    while (!existsSync(log) && Date.now() < deadline) await Bun.sleep(100);
    expect(existsSync(log)).toBe(true);
    const owned = join(root, '.context', 'test-stress', 'owned');
    const record = JSON.parse(readFileSync(join(owned, readdirSync(owned)[0]!), 'utf8')) as { databases: string[] };
    expect(record.databases.length).toBe(3); // blank template, primed brain, the iteration's own
    child.kill('SIGINT');
    expect(await exited).toBe(130);
    const tag = /^gbrain_stress_(\d+_[0-9a-f]+)_/.exec(record.databases[0]!)![1]!;
    expect(await stressDatabases(tag)).toEqual([]);
    expect(readdirSync(owned)).toEqual([]);
  }, 120_000);

  const brains = `import { isolatedPersistencePostgres } from ${JSON.stringify(join(REPO, 'test/helpers/persistence-postgres.ts'))};
import { configureGateway, resetGateway } from ${JSON.stringify(join(REPO, 'src/core/ai/gateway.ts'))};
import { withEnv } from ${JSON.stringify(join(REPO, 'test/helpers/with-env.ts'))};
import postgres from ${JSON.stringify(join(REPO, 'vendor/postgres/src/index.js'))};
import { appendFileSync } from 'node:fs';
import { afterAll, expect, test } from 'bun:test';
afterAll(() => resetGateway());
const url = process.env.DATABASE_URL;
const legacy = { embedding_model: 'openai:text-embedding-3-large', embedding_dimensions: 1536, env: {} };
const identity = async (b: Awaited<ReturnType<typeof isolatedPersistencePostgres>>) => (await b.engine.sql.unsafe("SELECT (SELECT brain_id::text FROM persistence_brain) AS brain, (SELECT token_secret FROM shared_skill_state) AS secret, (SELECT serving_epoch::text FROM shared_skill_state) AS epoch, (SELECT incarnation::text FROM sources WHERE id = 'default') AS incarnation"))[0]!;
`;
  const runBrains = (body: string, extra: Record<string, string> = {}, iterations = '1') => {
    const root = tree({ 'test/brains.test.ts': `${brains}${body}` });
    const log = join(root, 'log.txt');
    const r = spawnSync(process.execPath, [RUNNER, 'test/brains.test.ts', '--postgres', '--iterations', iterations, '--out', join(root, 'out')], { encoding: 'utf8', env: runnerEnv(root, { STRESS_FIXTURE_LOG: log, ...extra }), timeout: 180_000 });
    const output = readdirSync(join(root, 'out', 'receipts')).map(d => readFileSync(join(root, 'out', 'receipts', d, 'output.log'), 'utf8')).join('\n');
    return { status: r.status, text: `${r.stdout}\n${r.stderr}\n${output}`, output, seen: existsSync(log) ? readFileSync(log, 'utf8').trim().split('\n').map(l => JSON.parse(l)) : [], owned: readdirSync(join(root, '.context', 'test-stress', 'owned')) };
  };
  const pair = `// DATABASE_URL is unset as managedBrain (test/helpers/managed-brain.ts) does before it asks for a brain.
test.skipIf(!url)('two brains at once', () => withEnv({ DATABASE_URL: undefined }, async () => {
  configureGateway(legacy as never);
  const [a, b] = await Promise.all([isolatedPersistencePostgres(url!), isolatedPersistencePostgres(url!, 'module')]);
  try {
    await a.engine.sql.unsafe('CREATE TABLE leftover (id int)');
    expect((await b.engine.sql.unsafe("SELECT to_regclass('leftover') AS t"))[0]!.t).toBeNull();
    for (const x of [a, b]) appendFileSync(process.env.STRESS_FIXTURE_LOG!, JSON.stringify(await identity(x)) + '\\n');
  } finally { await a.close(); await b.close(); }
}), 120_000);
`;

  test('brains cloned at once and across iterations share no identity and no writes, and run no migration', () => {
    const r = runBrains(pair, {}, '2');
    expect(r.status, r.text).toBe(0);
    expect(r.seen).toHaveLength(4);
    for (const key of ['brain', 'secret', 'epoch', 'incarnation']) expect(new Set(r.seen.map(s => s[key])).size).toBe(4);
    expect(r.output).not.toContain('migration(s) applied');
    expect(r.owned).toEqual([]);
  }, 200_000);

  test('an opt-out exported around this suite does not reach its runs', () => withEnv({ GBRAIN_STRESS_LEGACY_SETUP: '1' }, async () => {
    const r = runBrains(pair);
    expect(r.status, r.text).toBe(0);
    expect(r.output).not.toContain('migration(s) applied');
  }), 200_000);

  test('GBRAIN_STRESS_LEGACY_SETUP=1 migrates every brain as before', () => {
    const r = runBrains(pair, { GBRAIN_STRESS_LEGACY_SETUP: '1' });
    expect(r.status, r.text).toBe(0);
    expect(r.output.match(/migration\(s\) applied/g)).toHaveLength(2);
  }, 200_000);

  test('another embedding shape or collation still migrates its own database, and the primed brain refuses connections', () => {
    const r = runBrains(`test.skipIf(!url)('not the primed shape', async () => {
  configureGateway(legacy as never);
  const c = await isolatedPersistencePostgres(url!, 'instance', 4, { collation: 'C' });
  try { expect((await c.engine.sql.unsafe('SELECT datcollate AS c FROM pg_database WHERE datname = current_database()'))[0]!.c).toBe('C'); } finally { await c.close(); }
  configureGateway({ ...legacy, embedding_dimensions: 256 } as never);
  const d = await isolatedPersistencePostgres(url!);
  try { expect((await d.engine.sql.unsafe("SELECT format_type(atttypid, atttypmod) AS t FROM pg_attribute WHERE attrelid = 'content_chunks'::regclass AND attname = 'embedding'"))[0]!.t).toBe('vector(256)'); } finally { await d.close(); }
  const sql = postgres(process.env.GBRAIN_TEST_PRIMED_BRAIN!, { max: 1 });
  try { await expect((async () => { await sql\`SELECT 1\`; })()).rejects.toThrow(/not currently accepting connections/); } finally { await sql.end(); }
}, 120_000);
`);
    expect(r.status, r.text).toBe(0);
    expect(r.output.match(/migration\(s\) applied/g)).toHaveLength(2);
  }, 200_000);

  test('the primed brain differs from a freshly migrated one only in generated identity and times', async () => {
    const r = runBrains(`test.skipIf(!url)('same content', async () => {
  configureGateway(legacy as never);
  const clock = postgres(url!, { max: 1 });
  const create = async () => { const [{ at }] = await clock.unsafe('SELECT clock_timestamp() AS at'); return { ...await isolatedPersistencePostgres(url!), start: Number(at) }; };
  const primed = await create(), other = await create();
  const fresh = await withEnv({ GBRAIN_TEST_PRIMED_BRAIN: undefined }, create);
  await clock.end();
  const shape = async (b: typeof fresh) => {
    const sql = b.engine.sql, out: Record<string, unknown> = {}, ids = new Set<string>(), old: string[] = [];
    for (const { t } of await sql.unsafe("SELECT c.relname AS t FROM pg_class c WHERE c.relkind = 'r' AND c.relnamespace = 'public'::regnamespace ORDER BY 1")) {
      const [row] = await sql.unsafe('SELECT count(*)::int AS n, coalesce(jsonb_agg(to_jsonb(x) ORDER BY to_jsonb(x)::text), \\'[]\\') AS rows FROM "' + t + '" x');
      out[t as string] = JSON.stringify(row).replace(/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}|[0-9a-f]{64}/g, id => { ids.add(t + ' ' + id); return '<id>'; }).replace(/\\d{4}-\\d\\d-\\d\\d[T ][\\d:.]+(?:Z|[+-]\\d\\d(?::\\d\\d)?)?/g, time => {
        const at = Date.parse(time.replace(' ', 'T').replace(/([+-]\\d\\d)$/, '$1:00'));
        if (!Number.isFinite(at)) throw new Error('unreadable time in ' + t + ': ' + time);
        if (at < b.start) old.push(t as string);
        return '<time>';
      });
    }
    out.triggers = (await sql.unsafe('SELECT tgname, tgenabled, pg_get_triggerdef(oid) AS d FROM pg_trigger WHERE NOT tgisinternal ORDER BY tgrelid::regclass::text, tgname')).map(x => JSON.stringify(x));
    out.indexes = (await sql.unsafe("SELECT indexdef FROM pg_indexes WHERE schemaname = 'public' ORDER BY 1")).map(x => x.indexdef);
    return { out, ids, old };
  };
  try {
    const [p, o, f] = [await shape(primed), await shape(other), await shape(fresh)];
    expect(p.out).toEqual(f.out);
    // No time in a brain may predate it (persistence_brain.writer_version_cutoff, say), unless a fresh install's does too.
    expect(p.old).toEqual(f.old);
    // An id two clones share must be a constant every install has; otherwise NEW_BRAIN_IDENTITY misses a generated value.
    expect([...p.ids].filter(id => o.ids.has(id) && !f.ids.has(id))).toEqual([]);
  } finally { await primed.close(); await other.close(); await fresh.close(); }
}, 120_000);
`);
    expect(r.status, r.text).toBe(0);
    expect(r.output.match(/migration\(s\) applied/g)).toHaveLength(1);
  }, 200_000);

  test('an exported direct URL or keyword language reaches neither the primed brain nor the tests\' databases', async () => {
    const other = `gbrain_stress_elsewhere_${process.pid}_test`;
    const admin = postgres(DB!, { max: 1, onnotice: () => {} });
    const url = new URL(DB!); url.pathname = `/${other}`;
    await admin.unsafe(`CREATE DATABASE ${other}`);
    try {
      const r = runBrains(`test.skipIf(!url)('primed as if nothing were exported', async () => {
  configureGateway(legacy as never);
  expect(process.env.GBRAIN_DIRECT_DATABASE_URL).toBeUndefined();
  // Read the primed brain itself: isolatedPersistencePostgres would replay the schema over a wrong language and hide it.
  const admin = postgres(url!, { max: 1 }), copy = new URL(process.env.GBRAIN_TEST_PRIMED_BRAIN!), primed = copy.pathname.slice(1);
  copy.pathname = '/' + primed.replace(/_test$/, '_copy_test');
  await admin.unsafe('CREATE DATABASE ' + copy.pathname.slice(1) + ' TEMPLATE ' + primed);
  const sql = postgres(copy.toString(), { max: 1 });
  try {
    const sources = (await sql.unsafe("SELECT prosrc FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND prosrc LIKE '%to_tsvector(%'")).map(x => x.prosrc).join(' ');
    expect(sources).toContain("'english'");
    expect(sources).not.toContain("'simple'");
  } finally { await sql.end(); await admin.unsafe('DROP DATABASE ' + copy.pathname.slice(1) + ' WITH (FORCE)'); await admin.end(); }
  const own = await isolatedPersistencePostgres(url!); // the exported language still applies to a brain that asks for it
  try { expect((await own.engine.sql.unsafe('SELECT count(*)::int AS n FROM sources'))[0]!.n).toBeGreaterThan(0); } finally { await own.close(); }
}, 120_000);
`, { GBRAIN_DIRECT_DATABASE_URL: url.toString(), GBRAIN_FTS_LANGUAGE: 'simple' });
      expect(r.status, r.text).toBe(0);
      expect(r.output.match(/migration\(s\) applied/g)).toHaveLength(1);
      const elsewhere = postgres(url.toString(), { max: 1 });
      try { expect((await elsewhere`SELECT count(*)::int AS n FROM pg_class WHERE relnamespace = 'public'::regnamespace`)[0]!.n).toBe(0); } finally { await elsewhere.end(); }
    } finally { await admin.unsafe(`DROP DATABASE IF EXISTS ${other} WITH (FORCE)`); await admin.end(); }
  }, 200_000);

  test('a run of E2E files only prepares no primed brain', () => {
    const root = tree({
      'scripts/run-e2e.sh': 'exec bun test --reporter=junit --reporter-outfile="$GBRAIN_TEST_RECEIPT_DIR/e2e.junit.xml" "$1"\n',
      'test/e2e/arm.test.ts': `${connect}import { test, expect } from 'bun:test';\ntest('no primed brain', async () => {\n  const sql = postgres(process.env.DATABASE_URL!, { max: 1 });\n  const [{ db }] = await sql\`SELECT current_database() AS db\`;\n  const primed = await sql\`SELECT 1 FROM pg_database WHERE datname = \${db.replace(/_i\\d+_test$/, '_brain_test')}\`;\n  await sql.end();\n  expect(db).toMatch(/_i1_test$/);\n  expect(primed).toHaveLength(0);\n  expect(process.env.GBRAIN_TEST_PRIMED_BRAIN).toBeUndefined();\n});\n`,
    });
    const r = spawnSync(process.execPath, [RUNNER, 'test/e2e/arm.test.ts', '--postgres', '--iterations', '1', '--out', join(root, 'out')], { encoding: 'utf8', env: runnerEnv(root), timeout: 120_000 });
    expect(r.status, `${r.stdout}\n${r.stderr}`).toBe(0);
    expect(r.stdout).toContain('1 passed');
    expect(r.stdout).not.toContain('primed brain unavailable');
  }, 150_000);

  const once = { 'test/arm.test.ts': `${connect}import { test } from 'bun:test';\ntest.skipIf(!process.env.DATABASE_URL)('connects', async () => {\n  const sql = postgres(process.env.DATABASE_URL!, { max: 1 });\n  await sql\`SELECT 1\`;\n  await sql.end();\n  appendFileSync(process.env.STRESS_FIXTURE_LOG!, (process.env.GBRAIN_TEST_PRIMED_BRAIN ?? 'unprimed') + '\\n');\n});\n` };
  /** A tree whose output directory already holds a file under the name the primer's home once had. */
  const withKept = () => {
    const root = tree({ ...once, 'out/prime-home/keep.txt': 'mine' }), log = join(root, 'log.txt');
    return { root, log, seen: () => existsSync(log) ? readFileSync(log, 'utf8').trim() : '',
      leftovers: () => ({ kept: readFileSync(join(root, 'out/prime-home/keep.txt'), 'utf8'), homes: readdirSync(join(root, 'out')).filter(x => x.startsWith('prime-home')), owned: readdirSync(join(root, '.context/test-stress/owned')) }) };
  };
  const clean = { kept: 'mine', homes: ['prime-home'], owned: [] as string[] };

  test('an admin URL that could name another database is refused before any connection', () => withCanary(async (canary, tables) => {
    await proxied({}, async (url, databases) => {
      const root = tree(once), host = new URL(url).host;
      for (const bad of [`${url}?database=${canary}`, `${url}?sslmode=disable&database=${canary}`, `${url}?user=other`, `${url}?options=-csearch_path%3Dx`, url.replace(host, `${host},${host}`), url.replace(host, ''), url.replace(/\/([^/]+)$/, '/%67brain_test')]) {
        const r = await runAsync(root, 'test/arm.test.ts', { GBRAIN_STRESS_ADMIN_URL: bad, STRESS_FIXTURE_LOG: join(root, 'log.txt') });
        expect(r.status, `${bad}\n${r.text}`).toBe(2);
        expect(r.text).toContain('refusing ');
      }
      expect(databases).toEqual([]);
      const ok = await runAsync(root, 'test/arm.test.ts', { GBRAIN_STRESS_ADMIN_URL: `${url}?sslmode=disable`, STRESS_FIXTURE_LOG: join(root, 'log.txt') });
      expect(ok.status, ok.text).toBe(0);
      expect(databases.filter(isPrimed).length).toBeGreaterThan(0);
    });
    expect(await tables()).toEqual(['keep']);
  }), 200_000);

  test('a primer that reaches another database, even one of the same name, writes nothing there', () => withCanary(async (canary, tables) => {
    await proxied({ route: database => isPrimed(database) ? canary : database }, async (url, databases) => {
      const t = withKept();
      const r = await runAsync(t.root, 'test/arm.test.ts', { GBRAIN_STRESS_ADMIN_URL: url, STRESS_FIXTURE_LOG: t.log });
      expect(r.status, r.text).toBe(0);
      expect(databases.some(isPrimed)).toBe(true);
      expect(r.text).toContain(`refusing to migrate database "${canary}"`);
      expect(t.seen()).toBe('unprimed');
      expect(t.leftovers()).toEqual(clean);
    });
    // The right name with another stamp, as if the name had resolved on another server.
    await proxied({ before: async text => text.includes('COMMENT ON DATABASE') ? text.replace(/ IS '[0-9a-f]{32}'/, ` IS '${'0'.repeat(32)}'`) : undefined }, async url => {
      const t = withKept();
      const r = await runAsync(t.root, 'test/arm.test.ts', { GBRAIN_STRESS_ADMIN_URL: url, STRESS_FIXTURE_LOG: t.log });
      expect(r.status, r.text).toBe(0);
      expect(r.text).toMatch(/refusing to migrate database "gbrain_stress_\w+_brain_test"/);
      expect(t.seen()).toBe('unprimed');
      expect(t.leftovers()).toEqual(clean);
    });
    expect(await tables()).toEqual(['keep']);
  }), 200_000);

  test('a database that already has the primed name is neither migrated nor dropped', async () => {
    const admin = postgres(DB!, { max: 1, onnotice: () => {} });
    let taken = '';
    try {
      await proxied({ before: async text => { const name = /CREATE DATABASE "(\w+_brain_test)"/.exec(text)?.[1]; if (name && !taken) { taken = name; await admin.unsafe(`CREATE DATABASE ${name}`); } } }, async url => {
        const t = withKept();
        const r = await runAsync(t.root, 'test/arm.test.ts', { GBRAIN_STRESS_ADMIN_URL: url, STRESS_FIXTURE_LOG: t.log });
        expect(r.status, r.text).toBe(0);
        expect(r.text).toContain('already exists');
        expect(t.seen()).toBe('unprimed');
        expect(t.leftovers()).toEqual(clean);
      });
      expect((await admin`SELECT 1 FROM pg_database WHERE datname = ${taken}`)).toHaveLength(1);
      const url = new URL(DB!); url.pathname = `/${taken}`;
      const sql = postgres(url.toString(), { max: 1 });
      try { expect((await sql`SELECT count(*)::int AS n FROM pg_class WHERE relnamespace = 'public'::regnamespace`)[0]!.n).toBe(0); } finally { await sql.end(); }
    } finally { if (taken) await admin.unsafe(`DROP DATABASE IF EXISTS ${taken} WITH (FORCE)`); await admin.end(); }
  }, 200_000);

  test('a stuck primer is killed at its deadline and the tests still run and leave receipts', async () => {
    let gone: Promise<unknown> | undefined;
    await proxied({ route: (database, client) => { if (!isPrimed(database)) return database; gone ??= new Promise(res => client.on('close', res)); return null; } }, async url => {
      const t = withKept();
      const r = await runAsync(t.root, 'test/arm.test.ts', { GBRAIN_STRESS_ADMIN_URL: `${url}?connect_timeout=600`, STRESS_FIXTURE_LOG: t.log, GBRAIN_STRESS_ITERATION_TIMEOUT_MS: '10000' });
      expect(r.status, r.text).toBe(0);
      expect(r.text).toContain('the migration exceeded 10 s and was killed');
      await gone!; // its connection closed, so the process is dead
      expect(t.seen()).toBe('unprimed');
      const manifest = JSON.parse(readFileSync(join(t.root, 'out/stress-manifest.json'), 'utf8'));
      expect(manifest.files[0]).toMatchObject({ status: 'pass', iterations: [{ executed: 1 }] });
      expect(readdirSync(join(t.root, 'out/receipts/arm.test.ts--i1')).filter(x => x.endsWith('.receipt'))).toHaveLength(1);
      expect(t.leftovers()).toEqual(clean);
    });
  }, 120_000);

  test('Ctrl-C during priming kills the primer and leaves no database, process or directory of the run', async () => {
    let kill!: (signal: NodeJS.Signals) => void, gone: Promise<unknown> | undefined;
    const names = new Set<string>();
    await proxied({ route: (database, client) => { if (!isPrimed(database)) return database; names.add(database); gone ??= new Promise(res => client.on('close', res)); kill('SIGINT'); return null; } }, async url => {
      const t = withKept();
      const r = await runAsync(t.root, 'test/arm.test.ts', { GBRAIN_STRESS_ADMIN_URL: `${url}?connect_timeout=600`, STRESS_FIXTURE_LOG: t.log }, k => { kill = k; });
      expect(r.status, r.text).toBe(130);
      await gone!;
      expect(names.size).toBe(1);
      expect(await stressDatabases([...names][0]!.slice('gbrain_stress_'.length, -'_brain_test'.length))).toEqual([]);
      expect(t.seen()).toBe('');
      expect(t.leftovers()).toEqual(clean);
    });
  }, 90_000);
});
