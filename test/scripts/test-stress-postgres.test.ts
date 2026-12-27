/**
 * scripts/stress/run.ts against a real PostgreSQL server: every database
 * iteration gets its own fresh database (CREATE DATABASE … TEMPLATE), a
 * gated arm that never connects fails, and owned databases are dropped after
 * the run and after Ctrl-C. Runs where DATABASE_URL names a test server
 * (test/postgres-unit-arms.txt, docs/TESTING.md#stress-gate).
 */
import { afterEach, describe, expect, test } from 'bun:test';
import { spawn, spawnSync } from 'node:child_process';
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { connect as dial, createServer, type AddressInfo, type Socket } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import postgres from '#postgres';
import { withEnv } from '../helpers/with-env.ts';
import { redact } from '../../scripts/stress/plan.ts';
import { isolatedPersistencePostgres } from '../helpers/persistence-postgres.ts';
import { disposableServer, publishesPostgres } from '../../scripts/stress/run.ts';

const REPO = join(import.meta.dir, '..', '..');
const RUNNER = join(REPO, 'scripts', 'stress', 'run.ts');
const DB = process.env.DATABASE_URL;
/** What identifies the test server when the runner would prime a brain on it; empty where it would not, and those tests skip. */
const SERVER = DB ? await disposableServer(DB).catch(() => '') : '';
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
 * end that client's connection; `after` sees each reply once it is passed back.
 */
async function proxied<T>(opts: { route?: (database: string, client: Socket) => string | null; before?: (statement: string, client: Socket) => Promise<void>; after?: (reply: Buffer, client: Socket) => void }, run: (url: string, databases: string[]) => Promise<T>): Promise<T> {
  const to = new URL(DB!), databases: string[] = [], sockets = new Set<Socket>();
  const server = createServer(client => {
    sockets.add(client); client.on('error', () => {}).on('close', () => sockets.delete(client));
    let head = Buffer.alloc(0), upstream: Socket | undefined, queue = Promise.resolve();
    client.on('data', (chunk: Buffer) => {
      if (upstream) { const out = upstream; queue = queue.then(async () => { await opts.before?.(chunk.toString('latin1'), client); out.write(chunk); }); return; }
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
      if (opts.after) upstream.on('data', (reply: Buffer) => opts.after!(reply, client));
    });
  });
  await new Promise<void>(res => server.listen(0, '127.0.0.1', res));
  const url = new URL(DB!); url.hostname = '127.0.0.1'; url.port = String((server.address() as AddressInfo).port);
  try { return await run(url.toString(), databases); } finally { for (const x of sockets) x.destroy(); server.close(); }
}
/** Run the stress runner without blocking this process, which serves the proxy. */
async function runAsync(root: string, file: string, env: Record<string, string>, started?: (pid: number) => void) {
  const child = spawn(process.execPath, [RUNNER, file, '--postgres', '--iterations', '1', '--out', join(root, 'out')], { env: runnerEnv(root, env), stdio: ['ignore', 'pipe', 'pipe'] });
  let text = '';
  for (const stream of [child.stdout, child.stderr]) stream.on('data', c => { text += c; });
  started?.(child.pid!);
  const status = await new Promise<number | null>(res => child.on('close', res));
  return { status, text: redact(text) };
}
const isPrimed = (database: string) => /^gbrain_stress_\w+_brain_test$/.test(database);
/** A second disposable database holding one table, `keep`; `tables` lists what it holds afterwards. */
async function withCanary<T>(run: (name: string, tables: () => Promise<string[]>) => Promise<T>, name = `gbrain_stress_canary_${process.pid}_test`): Promise<T> {
  const admin = postgres(DB!, { max: 1, onnotice: () => {} });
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
    expect(record.databases.length).toBe(SERVER ? 3 : 2); // blank template, the iteration's own, and a primed brain where one is prepared
    child.kill('SIGINT');
    expect(await exited).toBe(130);
    const tag = /^gbrain_stress_(\d+_[0-9a-f]+)_/.exec(record.databases[0]!)![1]!;
    expect(await stressDatabases(tag)).toEqual([]);
    expect(readdirSync(owned)).toEqual([]);
  }, 120_000);

  test('only a whole published-port entry for the exact port and address counts', () => {
    for (const ports of ['0.0.0.0:5432->5432/tcp', '127.0.0.1:5432->5432/tcp', '0.0.0.0:5432->5432/tcp, [::]:5432->5432/tcp', '8080/tcp, 127.0.0.1:5432->5432/tcp', '[::]:5432->5432/tcp,0.0.0.0:5432->5432/tcp']) {
      expect([ports, publishesPostgres(ports, '5432')]).toEqual([ports, true]);
    }
    for (const ports of ['', '5432/tcp', '0.0.0.0:15432->5432/tcp', '0.0.0.0:54321->5432/tcp', '0.0.0.0:5432->5433/tcp', '0.0.0.0:5432->15432/tcp', '0.0.0.0:5432->5432/udp', '0.0.0.0:5432->5432/tcpx',
      '10.0.0.1:5432->5432/tcp', '10.0.0.0.0:5432->5432/tcp', '0a0b0c0:5432->5432/tcp', '[::]:5432->5432/tcp', '0.0.0.0:5432-5433->5432-5433/tcp', 'x0.0.0.0:5432->5432/tcp']) {
      expect([ports, publishesPostgres(ports, '5432')]).toEqual([ports, false]);
    }
  });

  test('a clone resets its identity only while connected to its own database', () => withCanary(async (canary, tables) => withCanary(async primed => {
    await proxied({ route: database => database.startsWith('gbrain_test_persistence_') ? canary : database }, async (url, databases) => {
      const source = new URL(url); source.pathname = `/${primed}`;
      await withEnv({ GBRAIN_TEST_PRIMED_BRAIN: source.toString(), GBRAIN_DIRECT_DATABASE_URL: undefined, GBRAIN_FTS_LANGUAGE: undefined, GBRAIN_MIGRATE_VERBOSE: undefined },
        async () => { await expect(isolatedPersistencePostgres(url)).rejects.toThrow(`refusing to reset the identity of ${canary}`); });
      expect(databases.some(x => x.startsWith('gbrain_test_persistence_'))).toBe(true);
    });
    expect(await tables()).toEqual(['keep']);
  }, `gbrain_stress_clone_${process.pid}_brain_test`)), 60_000);

  test.skipIf(process.env.GITHUB_ACTIONS !== 'true')('the service container of a CI job is proven disposable, so the race hunt primes', async () => {
    expect(await disposableServer(DB!)).toMatch(/^\d+\/[\d.]+$/);
  });
});

describe.skipIf(!SERVER)('test:stress on a disposable server it can prime', () => {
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
    return { status: r.status, text: redact(`${r.stdout}\n${r.stderr}\n${output}`), output, seen: existsSync(log) ? readFileSync(log, 'utf8').trim().split('\n').map(l => JSON.parse(l)) : [], owned: readdirSync(join(root, '.context', 'test-stress', 'owned')) };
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
    // An id two clones share must be a constant every install has; otherwise newBrainIdentity misses a generated value.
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

  test('a run of E2E files only prepares no primed brain', async () => {
    const root = tree({
      'scripts/run-e2e.sh': 'exec bun test --reporter=junit --reporter-outfile="$GBRAIN_TEST_RECEIPT_DIR/e2e.junit.xml" "$1"\n',
      'test/e2e/arm.test.ts': `${connect}import { test, expect } from 'bun:test';\ntest('no primed brain', async () => {\n  const sql = postgres(process.env.DATABASE_URL!, { max: 1 });\n  const [{ db }] = await sql\`SELECT current_database() AS db\`;\n  const primed = await sql\`SELECT 1 FROM pg_database WHERE datname = \${db.replace(/_i\\d+_test$/, '_brain_test')}\`;\n  await sql.end();\n  expect(db).toMatch(/_i1_test$/);\n  expect(primed).toHaveLength(0);\n  expect(process.env.GBRAIN_TEST_PRIMED_BRAIN).toBeUndefined();\n});\n`,
    });
    const r = await runAsync(root, 'test/e2e/arm.test.ts', {});
    expect(r.status, r.text).toBe(0);
    expect(r.text).toContain('1 passed');
    expect(r.text).not.toContain('primed brain unavailable');
  }, 150_000);

  const once = { 'test/arm.test.ts': `${connect}import { test } from 'bun:test';\ntest.skipIf(!process.env.DATABASE_URL)('connects', async () => {\n  const sql = postgres(process.env.DATABASE_URL!, { max: 1 });\n  await sql\`SELECT 1\`;\n  await sql.end();\n  appendFileSync(process.env.STRESS_FIXTURE_LOG!, (process.env.GBRAIN_TEST_PRIMED_BRAIN ? 'primed' : 'unprimed') + '\\n');\n});\n` };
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
      const bad: Record<string, string> = {
        'another database': `${url}?database=${canary}`, 'another database after a setting': `${url}?sslmode=disable&database=${canary}`, 'another user': `${url}?user=other`,
        'server options': `${url}?options=-csearch_path%3Dx`, 'two hosts': url.replace(host, `${host},${host}`), 'no host': url.replace(host, ''), 'an encoded name': url.replace(/\/([^/]+)$/, '/%67brain_test'),
      };
      for (const [what, admin] of Object.entries(bad)) {
        const r = await runAsync(root, 'test/arm.test.ts', { GBRAIN_STRESS_ADMIN_URL: admin, STRESS_FIXTURE_LOG: join(root, 'log.txt') });
        expect([what, r.status, r.text.includes('refusing ')]).toEqual([what, 2, true]);
      }
      expect(databases).toEqual([]);
    });
    expect(await tables()).toEqual(['keep']);
  }), 200_000);

  test('no brain is primed through an endpoint that is not proven, or that could carry a TLS policy; the tests still run', async () => {
    const expectUnprimed = async (env: Record<string, string>, why: string) => {
      const t = withKept(), r = await runAsync(t.root, 'test/arm.test.ts', { ...env, STRESS_FIXTURE_LOG: t.log });
      expect(r.status, r.text).toBe(0);
      expect(r.text).toContain(`primed brain unavailable, tests migrate their own databases: ${why}`);
      expect(t.seen()).toBe('unprimed');
      expect(t.leftovers()).toEqual(clean);
    };
    // A loopback address in front of the very same server: the address alone proves nothing.
    await proxied({}, async (url, databases) => {
      await expectUnprimed({ GBRAIN_STRESS_ADMIN_URL: url }, 'its server is not a container of this job');
      expect(databases.filter(isPrimed)).toEqual([]);
    });
    const named = new URL(DB!); named.hostname = 'localhost';
    await expectUnprimed({ GBRAIN_STRESS_ADMIN_URL: named.toString() }, 'the admin URL is not a plain 127.0.0.1 address');
    await expectUnprimed({ GBRAIN_STRESS_ADMIN_URL: `${DB}?sslmode=prefer` }, 'the admin URL is not a plain 127.0.0.1 address');
    await expectUnprimed({ PGSSLMODE: 'prefer' }, 'PGSSLMODE sets a connection security policy');
    await expectUnprimed({ DOCKER_HOST: 'tcp://127.0.0.1:1' }, 'no local Docker daemon');
    await expect(disposableServer(DB!, 'another-compose-project')).rejects.toThrow('its server is not a container of this job');
  }, 200_000);

  test('no brain is primed when PostgreSQL inside the publishing container is not the server the URL reaches', async () => {
    // The real Docker CLI, except for what PostgreSQL inside the container answers.
    const docker = Bun.which('docker')!;
    for (const answer of [`echo '${SERVER}0'`, 'exit 1']) {
      const bin = tree({ docker: `#!/bin/sh\nif [ "$1" = exec ]; then ${answer}; else exec '${docker}' "$@"; fi\n` });
      chmodSync(join(bin, 'docker'), 0o755);
      const t = withKept(), r = await runAsync(t.root, 'test/arm.test.ts', { PATH: `${bin}:${process.env.PATH}`, STRESS_FIXTURE_LOG: t.log });
      expect(r.status, r.text).toBe(0);
      expect(r.text).toContain('primed brain unavailable, tests migrate their own databases: its server is not the one in the container publishing that port');
      expect(t.seen()).toBe('unprimed');
      expect(t.leftovers()).toEqual(clean);
    }
  }, 120_000);

  test('a role that may create databases but not reset a clone gets no primed brain', async () => {
    const role = `gbrain_stress_plain_${process.pid}`, admin = postgres(DB!, { max: 1, onnotice: () => {} });
    let created = false;
    try {
      await admin.unsafe(`CREATE ROLE ${role} LOGIN CREATEDB PASSWORD '${role}'`);
      created = true;
      const url = new URL(DB!); url.username = role; url.password = role;
      const t = withKept(), r = await runAsync(t.root, 'test/arm.test.ts', { GBRAIN_STRESS_ADMIN_URL: url.toString(), STRESS_FIXTURE_LOG: t.log });
      expect(r.status, r.text).toBe(0);
      expect(r.text).toContain('permission denied to set parameter "session_replication_role"');
      expect(t.seen()).toBe('unprimed');
      expect(t.leftovers()).toEqual(clean);
    } finally { if (created) await admin.unsafe(`DROP ROLE ${role}`); await admin.end(); }
  }, 120_000);

  /** The migration process alone, given `url` as the way to database `name` on `server`. */
  const migrate = async (url: string, name: string, server = SERVER) => {
    const home = tree({}), to = new URL(url); to.pathname = `/${name}`;
    const child = spawn(process.execPath, ['--no-env-file', RUNNER, '--prime-brain'], { cwd: home, env: { PATH: process.env.PATH, HOME: home, GBRAIN_HOME: home, GBRAIN_DISABLE_DIRECT_POOL: '1', GBRAIN_POOL_IDLE_TIMEOUT_S: '0' }, stdio: ['pipe', 'ignore', 'pipe'] });
    let text = '';
    child.stderr.on('data', c => { text += c; });
    child.stdin.end(JSON.stringify({ url: to.toString(), name, server }));
    const status = await new Promise<number | null>(res => child.on('close', res));
    return { status, text: redact(text) };
  };
  const target = `gbrain_stress_target_${process.pid}_brain_test`;

  test('the migration writes nothing unless each of its sessions is on the named database of the named server', () => withCanary((canary, canaryTables) => withCanary(async (_, tables) => {
    for (const astray of [1, 2, 3, 4]) {
      let n = 0;
      await proxied({ route: database => ++n === astray ? canary : database }, async (url, databases) => {
        const r = await migrate(url, target);
        expect(r.status, r.text).not.toBe(0);
        expect(r.text).toContain(`refusing to migrate database "${canary}"`);
        expect(databases).toHaveLength(4);
      });
    }
    const r = await migrate(DB!, target, `${SERVER}0`); // the same name on another server
    expect(r.status, r.text).not.toBe(0);
    expect(r.text).toContain(`refusing to migrate database "${target}"`);
    expect(await tables()).toEqual(['keep']);
    expect(await canaryTables()).toEqual(['keep']);
  }, target)), 200_000);

  test('a session lost during the migration is never replaced: the migration fails', () => withCanary(async (canary, tables) => withCanary(async () => {
    // Once the schema replay is under way, close every session but the lock holder's as soon as one has its reply: the next
    // statement needs a new connection, and any new one leads to the canary.
    const clients: Socket[] = [];
    let holder: Socket | undefined, replaying = false, cut = 0;
    await proxied({
      route: (database, client) => clients.push(client) > 4 ? canary : database,
      before: async (text, client) => { if (text.includes('advisory')) holder ??= client; replaying ||= text.includes('CREATE TABLE'); },
      after: (reply, client) => {
        if (!replaying || cut || client === holder || reply.subarray(-6).toString('latin1') !== 'Z\0\0\0\x05I') return;
        for (const other of clients) if (other !== holder) { cut++; other.end(); }
      },
    }, async (url, databases) => {
      const r = await migrate(url, target);
      expect(cut).toBe(3);
      expect(databases).toHaveLength(4);
      expect(r.status, r.text).not.toBe(0);
    });
    expect(await tables()).toEqual(['keep']);
  }, target)), 120_000);

  test('a database that already has a name the run picks is neither used nor dropped', async () => {
    const admin = postgres(DB!, { max: 1, onnotice: () => {} });
    let taken = '';
    try {
      await proxied({ before: async text => { const name = /CREATE DATABASE "(\w+_tmpl_test)"/.exec(text)?.[1]; if (name && !taken) { await admin.unsafe(`CREATE DATABASE ${name}`); taken = name; } } }, async url => {
        const t = withKept();
        const r = await runAsync(t.root, 'test/arm.test.ts', { GBRAIN_STRESS_ADMIN_URL: url, STRESS_FIXTURE_LOG: t.log });
        expect(r.status, r.text).toBe(2);
        expect(r.text).toContain('already exists');
        expect(t.seen()).toBe('');
        expect(t.leftovers()).toEqual(clean);
      });
      expect(taken).not.toBe('');
      expect(await admin`SELECT 1 FROM pg_database WHERE datname = ${taken}`).toHaveLength(1);
    } finally { if (taken) await admin.unsafe(`DROP DATABASE IF EXISTS ${taken} WITH (FORCE)`); await admin.end(); }
  }, 120_000);

  /** Run once with the migration held at its schema lock; `stuck` runs when all its sessions are open. */
  const withStuckPrimer = async (env: Record<string, string>, stuck: (runner: number) => void) => {
    const t = withKept(), admin = postgres(DB!, { max: 1, onnotice: () => {} });
    let holder: ReturnType<typeof postgres> | undefined, primer = 0, name = '', done = false, held: Promise<void> | undefined;
    const hold = async (runner: number) => {
      while (!name && !done) { name = String((await admin`SELECT datname FROM pg_database WHERE datname LIKE ${`gbrain_stress_${runner}_%_brain_test`}`)[0]?.datname ?? ''); }
      if (done) return;
      const url = new URL(DB!); url.pathname = `/${name}`;
      holder = postgres(url.toString(), { max: 1, onnotice: () => {} });
      await holder`SELECT pg_advisory_lock(42)`;
      while (!done && Number((await admin`SELECT count(*)::int AS n FROM pg_stat_activity WHERE datname = ${name}`)[0]!.n) < 5) await Bun.sleep(20);
      primer = Number(spawnSync('pgrep', ['-P', String(runner), '-f', 'prime-brain'], { encoding: 'utf8' }).stdout.trim());
      stuck(runner);
    };
    try {
      const r = await runAsync(t.root, 'test/arm.test.ts', { ...env, STRESS_FIXTURE_LOG: t.log }, runner => { held = hold(runner); });
      done = true;
      await held;
      expect(primer, r.text).toBeGreaterThan(0);
      expect(() => process.kill(primer, 0)).toThrow(); // reaped
      expect(await admin`SELECT 1 FROM pg_database WHERE datname = ${name}`).toHaveLength(0);
      expect(t.leftovers()).toEqual(clean);
      return { ...t, ...r };
    } finally { done = true; await holder?.end({ timeout: 1 }).catch(() => {}); await admin.end(); }
  };

  test('a stuck primer is killed at its deadline and the tests still run and leave receipts', async () => {
    const r = await withStuckPrimer({ GBRAIN_STRESS_ITERATION_TIMEOUT_MS: '10000' }, () => {});
    expect(r.status, r.text).toBe(0);
    expect(r.text).toContain('the migration exceeded 10 s and was killed');
    expect(r.seen()).toBe('unprimed');
    const manifest = JSON.parse(readFileSync(join(r.root, 'out/stress-manifest.json'), 'utf8'));
    expect(manifest.files[0]).toMatchObject({ status: 'pass', iterations: [{ executed: 1 }] });
    expect(readdirSync(join(r.root, 'out/receipts/arm.test.ts--i1')).filter(x => x.endsWith('.receipt'))).toHaveLength(1);
  }, 120_000);

  test('Ctrl-C during priming kills the primer and leaves no database, process or directory of the run', async () => {
    const r = await withStuckPrimer({}, runner => process.kill(runner, 'SIGINT'));
    expect(r.status, r.text).toBe(130);
    expect(r.seen()).toBe('');
  }, 90_000);
});
