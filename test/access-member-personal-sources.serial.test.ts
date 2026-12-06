/**
 * GST-3747: the CLI and a real serve --http agree on personal sources.
 *
 * 1. Protects: `gbrain <read> --as <member>` previews exactly what that member's key reads over a real
 *    `gbrain serve --http`: another member's personal source is out of get (named and unnamed), search, query, find and
 *    --source __all__, naming it is refused with permission_denied, the member's own personal source stays, and the
 *    owner (preview and key) reads everything. `gbrain access check --token` reports the same reads_now. A page --as
 *    cannot read (a folder rule) gets the same not-found answer as a missing slug, so the hint names no source.
 * 2. Fails when: --as shows a personal source the member's key does not read (or hides one it does), a member key
 *    reads another member's personal source over HTTP, or access check disagrees with what the key reads.
 * 3. Existing coverage: test/access-member-personal-sources-preview.serial.test.ts (the --as preview matrix over
 *    every read path, held to the same map each key must read here), test/access-member-personal-sources.test.ts
 *    (in-process dispatch, PGLite and Postgres), test/access-as.serial.test.ts (--as readers and privacy).
 * 4. Real seams: src/cli.ts as subprocesses on a keyless repo-less PGLite brain set up with the documented commands
 *    (sources add, access member add, access member source add, access owner set, put, auth create;
 *    test/helpers/personal-sources-cli.ts), then a real `gbrain serve --http` answering MCP tools/call over fetch.
 */
import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { spawn, type ChildProcess } from 'node:child_process';
import { createServer } from 'node:net';
import { encodeDeepResearchId } from '../src/core/deep-research-id.ts';
import { CLI, personalBrain, seedPersonalBrain, type PersonalBrain } from './helpers/personal-sources-cli.ts';
import { OWNER_MEMBER, PERSONAL_KEYS, PERSONAL_PAGES, personalReads, readNames, readingExactly, type PersonalKey } from './helpers/personal-sources-fixture.ts';

let brain: PersonalBrain;
let root: string;
let tokens: Record<string, string>;
let env: PersonalBrain['env'], cli: PersonalBrain['cli'], must: PersonalBrain['must'];

beforeAll(async () => {
  brain = personalBrain();
  ({ root, tokens, env, cli, must } = brain);
  await seedPersonalBrain(brain, { keys: true });
}, 300_000);

afterAll(() => { brain?.cleanup(); });

describe('--as previews personal sources the way member keys read them (repo-less PGLite)', () => {
  test('--as naming another member\'s personal source is refused with permission_denied', async () => {
    for (const args of [['get', PERSONAL_PAGES.pat.slug, '--source', PERSONAL_PAGES.pat.source], ['search', PERSONAL_PAGES.pat.canary, '--source-id', PERSONAL_PAGES.pat.source]]) {
      const r = await cli([...args, '--as', 'quin-example', '--json']);
      expect({ args, exit: r.exitCode === 0 }).toEqual({ args, exit: false });
      expect(r.stdout + r.stderr).not.toContain(PERSONAL_PAGES.pat.canary);
      expect(JSON.parse(r.stdout)).toMatchObject({ code: 'permission_denied' });
    }
  }, 120_000);

  test('--as on a write keeps refusing --source __all__ instead of writing to one source', async () => {
    await must(['put', 'notes/keep-me', '--source-id', 'default'], '---\ntype: note\ntitle: Keep\n---\n# Keep\n\nStill here.\n');
    for (const args of [['delete', 'notes/keep-me'], ['put', 'notes/keep-me']]) {
      const r = await cli([...args, '--source', '__all__', '--as', 'quin-example', '--json'], '---\ntype: note\ntitle: Keep\n---\n# Keep\n\nReplaced.\n');
      expect({ args, exit: r.exitCode === 0, code: JSON.parse(r.stdout).code }).toEqual({ args, exit: false, code: 'invalid_params' });
    }
    expect((await must(['get', 'notes/keep-me', '--source', 'default'])).stdout).toContain('Still here.');
  }, 120_000);

  test('--as moves off a brain default that is another member\'s personal source instead of refusing', async () => {
    await must(['sources', 'default', PERSONAL_PAGES.pat.source]);
    try {
      const r = await cli(['search', PERSONAL_PAGES.quin.canary, '--as', 'quin-example']);
      expect({ exit: r.exitCode, quin: r.stdout.includes(PERSONAL_PAGES.quin.canary), pat: (r.stdout + r.stderr).includes(PERSONAL_PAGES.pat.canary) }).toEqual({ exit: 0, quin: true, pat: false });
    } finally {
      await must(['sources', 'default', 'default']);
    }
  }, 120_000);

  test('--as fetch of another member\'s personal page answers like a missing page', async () => {
    const fetch = async (source: string, slug: string) => cli(['fetch', encodeDeepResearchId(source, slug), '--as', 'quin-example', '--json']);
    const hidden = await fetch(PERSONAL_PAGES.pat.source, PERSONAL_PAGES.pat.slug);
    const absent = await fetch(PERSONAL_PAGES.team.source, 'chats/absent-page');
    expect(hidden.stdout + hidden.stderr).not.toContain(PERSONAL_PAGES.pat.canary);
    const shape = (r: { stdout: string; exitCode: number }) => ({ exit: r.exitCode, ...(({ code, message, suggestion }) => ({ code, message, suggestion }))(JSON.parse(r.stdout)) });
    expect(shape(hidden)).toEqual(shape(absent));
    expect((await fetch(PERSONAL_PAGES.quin.source, PERSONAL_PAGES.quin.slug)).stdout).toContain(PERSONAL_PAGES.quin.canary);
  }, 120_000);

  test('the plain local CLI is unchanged: it reads every source', async () => {
    const r = await must(['search', PERSONAL_PAGES.pat.canary, '--source', '__all__']);
    expect(r.stdout).toContain(PERSONAL_PAGES.pat.canary);
  }, 60_000);

  test('access check --token reports what each key reads', async () => {
    const readsNow = async (token: string, as?: string) => (JSON.parse((await must(['access', 'check', '--token', token, ...(as ? ['--as', as] : []), '--json'])).stdout).reads_now as string[]).slice().sort();
    const own = (key: PersonalKey) => ['default', PERSONAL_PAGES[key].source, PERSONAL_PAGES.team.source].sort();
    expect(await readsNow('quin-key')).toEqual(own('quin'));
    expect(await readsNow('quin-key', 'quin-example')).toEqual(own('quin'));
    expect(await readsNow('pat-key')).toEqual(own('pat'));
    expect(await readsNow('owner-key')).toEqual(['default', ...PERSONAL_KEYS.map(k => PERSONAL_PAGES[k].source)].sort());
    expect(await readsNow('quin-named')).toEqual([PERSONAL_PAGES.pat.source, PERSONAL_PAGES.team.source].sort());
  }, 120_000);
});

describe('--as answers a page it cannot read exactly like an absent one', () => {
  const HIDDEN = 'private/pat/plan';
  const ABSENT = 'private/pat/nothing';
  const team = PERSONAL_PAGES.team.source;

  beforeAll(async () => {
    await must(['access', 'rule', 'add', '--id', 'folder-pat', '--prefix', 'private/pat/', '--readers', `member:pat-example,member:${OWNER_MEMBER}`, '--source', team, '--yes']);
    await must(['put', HIDDEN, '--source-id', team], '---\ntype: note\ntitle: Plan\n---\n# Plan\n\nThe plan zebracanaryfolder is late.\n');
  }, 120_000);

  test('get under --as: text and JSON, exit code included, are the same for a folder-ruled page and a missing slug', async () => {
    const answer = async (slug: string, extra: string[]) => {
      const r = await cli(['get', slug, ...extra, '--as', 'quin-example']);
      return { exit: r.exitCode, stdout: r.stdout.replaceAll(slug, '<slug>'), stderr: r.stderr.replaceAll(slug, '<slug>') };
    };
    for (const extra of [['--source', team], [], ['--source', team, '--json'], ['--json']]) {
      const hidden = await answer(HIDDEN, extra);
      expect(hidden.stdout + hidden.stderr).not.toContain('zebracanaryfolder');
      expect(hidden.exit).not.toBe(0);
      expect({ extra, ...hidden }).toEqual({ extra, ...await answer(ABSENT, extra) });
    }
  }, 240_000);

  test('the plain local CLI still names the source a page lives in', async () => {
    const r = await cli(['get', HIDDEN, '--source', 'default', '--json']);
    expect(r.exitCode).not.toBe(0);
    expect(JSON.parse(r.stdout).suggestion).toContain(`Page exists in source '${team}'`);
  }, 120_000);
});

describe('a real serve --http reads personal sources the way --as previewed them', () => {
  let server: ChildProcess | undefined;
  let base = '';

  async function call(token: string, name: string, args: Record<string, unknown>): Promise<{ isError: boolean; text: string }> {
    const res = await fetch(`${base}/mcp`, { method: 'POST', headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json', Accept: 'application/json, text/event-stream' },
      body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'tools/call', params: { name, arguments: args } }) });
    const body = await res.text();
    const data = body.split('\n').filter(l => l.startsWith('data: ')).map(l => l.slice(6)).pop() ?? body;
    const result = (JSON.parse(data) as { result?: { isError?: boolean; content?: Array<{ text: string }> } }).result ?? {};
    return { isError: result.isError === true, text: (result.content ?? []).map(c => c.text).join('\n') };
  }

  async function keySeenBy(token: string): Promise<Record<string, PersonalKey[]>> {
    const out: Record<string, PersonalKey[]> = {};
    for (const key of PERSONAL_KEYS) {
      for (const [label, op, params] of personalReads(key)) {
        const { text } = await call(token, op, params);
        (out[label] ??= []);
        if (readNames(label, text, key)) out[label]!.push(key);
      }
    }
    return out;
  }

  beforeAll(async () => {
    const port = await new Promise<number>((done, fail) => {
      const s = createServer();
      s.once('error', fail);
      s.listen(0, '127.0.0.1', () => { const p = (s.address() as { port: number }).port; s.close(() => done(p)); });
    });
    base = `http://127.0.0.1:${port}`;
    server = spawn('bun', ['run', CLI, 'serve', '--http', '--bind', '127.0.0.1', '--port', String(port), '--public-url', base], { cwd: root, env: env(), stdio: ['ignore', 'pipe', 'pipe'] });
    let serr = '';
    server.stderr?.on('data', (d: Buffer) => { serr += d.toString(); });
    for (let i = 0; i < 240; i++) {
      try { if ((await fetch(`${base}/health`)).ok) return; } catch { /* not up yet */ }
      await Bun.sleep(500);
    }
    throw new Error(`serve --http did not become ready:\n${serr}`);
  }, 180_000);

  afterAll(async () => {
    if (!server) return;
    server.kill('SIGTERM');
    await new Promise(done => { if (server!.exitCode !== null) done(null); else server!.once('exit', done); });
  });

  test('each member key reads exactly what --as previewed for its member', async () => {
    expect(await keySeenBy(tokens['quin-key']!)).toEqual(readingExactly(['quin', 'team']));
    expect(await keySeenBy(tokens['pat-key']!)).toEqual(readingExactly(['pat', 'team']));
    expect(await keySeenBy(tokens['owner-key']!)).toEqual(readingExactly(PERSONAL_KEYS));
  }, 600_000);

  test('a member key naming another member\'s personal source is refused; a grant that names it keeps it', async () => {
    const named = await call(tokens['quin-key']!, 'get_page', { slug: PERSONAL_PAGES.pat.slug, source_id: PERSONAL_PAGES.pat.source });
    expect(named.isError).toBe(true);
    expect(named.text).toContain('permission_denied');
    expect(named.text).not.toContain(PERSONAL_PAGES.pat.canary);
    const granted = await call(tokens['quin-named']!, 'get_page', { slug: PERSONAL_PAGES.pat.slug, source_id: PERSONAL_PAGES.pat.source });
    expect(granted.text).toContain(PERSONAL_PAGES.pat.canary);
  }, 120_000);
});
