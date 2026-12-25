/**
 * A think that no model answered is an error, never a logged success (the 2026-12-24 retired-model outage: a relay
 * answered 400 `model_retired`, think returned a stub, and mcp_request_log said success).
 *
 * 1. Protects: with a model configured, a refused, failed or empty call makes the CLI exit non-zero and the MCP op return
 *    isError, naming the HTTP status and code and no provider or prompt text; mcp_request_log says error; and
 *    chat_usage_log holds one countable `think:failed:*` row per refused call.
 * 2. Fails when: the stub answer comes back, the ledger row is lost on CLI exit, or a provider message reaches a caller.
 * 3. Existing coverage: test/think-extractive.serial.test.ts pins the synthesize verb's own extractive fallback.
 * 4. Real seams: the real CLI and `serve --http` on one PGLite brain, against a loopback provider.
 *
 * Serial: spawns the CLI and an HTTP serve.
 */
import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { spawn } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StreamableHTTPClientTransport } from '@modelcontextprotocol/sdk/client/streamableHttp.js';
import { keylessBrainEnv } from './helpers/provider-env.ts';
import { PGLiteEngine } from '../src/core/pglite-engine.ts';
import { AIConfigError } from '../src/core/ai/errors.ts';
import { describeLlmFailure, thinkNoAnswerError } from '../src/core/think/no-answer.ts';

const CLI = join(import.meta.dir, '..', 'src', 'cli.ts');
const MODEL = 'anthropic:claude-fable-5-1';
const QUESTION = 'what does the kettle page say?';
/** Set to answer 200 with no text instead of the refusal. */
let emptyReply = false;
let provider: ReturnType<typeof Bun.serve>;
let home: string;

const env = () => keylessBrainEnv(process.env, home, {
  DATABASE_URL: undefined, GBRAIN_DATABASE_URL: undefined, GBRAIN_SOURCE: undefined,
  ANTHROPIC_API_KEY: 'fake-anthropic', ANTHROPIC_BASE_URL: `http://127.0.0.1:${provider.port}/v1`,
  GBRAIN_NON_INTERACTIVE: '1', GBRAIN_SKIP_STARTUP_HOOKS: '1', NO_COLOR: '1',
});

async function gbrain(...args: string[]) {
  const proc = Bun.spawn([process.execPath, '--no-env-file', CLI, ...args], { cwd: home, env: env(), stdin: Bun.file('/dev/null'), stdout: 'pipe', stderr: 'pipe' });
  const [stdout, stderr, exitCode] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited]);
  return { stdout, stderr, exitCode };
}

async function rows<T>(sql: string): Promise<T[]> {
  const engine = new PGLiteEngine();
  await engine.connect({ database_path: join(home, '.gbrain', 'brain.pglite') });
  try { return await engine.executeRaw<T>(sql); } finally { await engine.disconnect(); }
}
const failedCalls = () => rows<{ model: string; phase: string; n: number }>(
  "SELECT model, phase, count(*)::int AS n FROM chat_usage_log WHERE phase LIKE '%:failed:%' GROUP BY 1, 2");

beforeAll(async () => {
  provider = Bun.serve({ port: 0, hostname: '127.0.0.1', fetch: () => emptyReply
    ? Response.json({ id: 'm', type: 'message', role: 'assistant', model: 'claude-fable-5-1', content: [], stop_reason: 'end_turn', usage: { input_tokens: 5, output_tokens: 0 } })
    : Response.json({ type: 'error', error: { type: 'invalid_request_error', code: 'model_retired', message: `retired; you asked: ${QUESTION}` } }, { status: 400 }) });
  home = mkdtempSync(join(tmpdir(), 'gbrain-think-no-answer-'));
  const init = await gbrain('init', '--pglite', '--no-embedding', '--json');
  if (init.exitCode !== 0) throw new Error(`init failed:\n${init.stdout}\n${init.stderr}`);
  mkdirSync(join(home, 'notes'));
  writeFileSync(join(home, 'notes', 'kettle.md'), '---\ntitle: Kettle\n---\n\nThe kettle page says tea.\n');
  for (const args of [['import', join(home, 'notes'), '--no-embed'], ['config', 'set', 'models.think', MODEL]]) {
    const r = await gbrain(...args);
    if (r.exitCode !== 0) throw new Error(`${args.join(' ')} failed:\n${r.stdout}\n${r.stderr}`);
  }
}, 240_000);
afterAll(() => { provider?.stop(true); if (home) rmSync(home, { recursive: true, force: true }); });

describe('a think no model answered', () => {
  test('CLI: a retired model exits non-zero with status and code, and leaves one failed ledger row', async () => {
    const r = await gbrain('think', QUESTION, '--json');
    expect(r.exitCode).not.toBe(0);
    const body = JSON.parse(r.stdout);
    expect(body.code).toBe('unavailable');
    expect(body.message).toContain(`${MODEL}: HTTP 400 model_retired`);
    expect(body.suggestion).toContain('models.think');
    expect(r.stdout).not.toContain('you asked');
    expect(await failedCalls()).toEqual([{ model: MODEL, phase: 'think:failed:400:model_retired', n: 1 }]);
  }, 120_000);

  test('CLI: an explicit --model is refused with the same status and code, and counted', async () => {
    const r = await gbrain('think', QUESTION, '--model', MODEL);
    expect(r.exitCode).not.toBe(0);
    expect(r.stderr).toContain('was refused: HTTP 400 model_retired');
    expect((await failedCalls())[0]?.n).toBe(2);
  }, 120_000);

  test('MCP over HTTP: refused and empty calls are isError and logged as error', async () => {
    const reg = await gbrain('auth', 'register-client', 'think-client', '--grant-types', 'client_credentials', '--scopes', 'read write', '--token-endpoint-auth-method', 'client_secret_post');
    const id = /Client ID:\s+(\S+)/.exec(reg.stdout)![1]!, secret = /Client Secret:\s+(\S+)/.exec(reg.stdout)![1]!;
    const port = await new Promise<number>(resolve => {
      const s = createServer();
      s.listen(0, '127.0.0.1', () => { const a = s.address(); s.close(() => resolve(typeof a === 'object' && a ? a.port : 0)); });
    });
    const base = `http://127.0.0.1:${port}`;
    const server = spawn(process.execPath, ['--no-env-file', CLI, 'serve', '--http', '--bind', '127.0.0.1', '--port', String(port), '--public-url', base],
      { cwd: home, env: env(), stdio: 'ignore' });
    try {
      let up = false;
      for (let i = 0; i < 120 && !up; i++) {
        try { up = (await fetch(`${base}/health`)).ok; } catch { /* not up yet */ }
        if (!up) await Bun.sleep(500);
      }
      expect(up).toBe(true);
      const minted = await fetch(`${base}/token`, { method: 'POST', headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: new URLSearchParams({ grant_type: 'client_credentials', client_id: id, client_secret: secret, scope: 'read write' }) });
      const { access_token } = await minted.json() as { access_token: string };
      const client = new Client({ name: 'think-no-answer', version: '1' }, { capabilities: {} });
      await client.connect(new StreamableHTTPClientTransport(new URL(`${base}/mcp`), { requestInit: { headers: { Authorization: `Bearer ${access_token}` } } }));
      const think = async () => await client.callTool({ name: 'think', arguments: { question: QUESTION } }, undefined, { timeout: 60_000 }) as { isError?: boolean; content: Array<{ text: string }> };
      const refused = await think();
      expect(refused.isError).toBe(true);
      expect(JSON.parse(refused.content[0]!.text).message).toContain('HTTP 400 model_retired');
      expect(JSON.stringify(refused)).not.toContain('you asked');
      emptyReply = true;
      const empty = await think();
      expect(empty.isError).toBe(true);
      await client.close();
    } finally {
      emptyReply = false;
      const gone = new Promise(resolve => { if (server.exitCode !== null) resolve(null); else server.once('exit', resolve); });
      server.kill('SIGTERM');
      await gone;
    }
    const log = await rows<{ status: string; error_message: string }>("SELECT status, error_message FROM mcp_request_log WHERE operation = 'think' ORDER BY id");
    expect(log.map(l => l.status)).toEqual(['error', 'error']);
    expect(log[0]!.error_message).toContain('HTTP 400 model_retired');
    expect((await failedCalls())[0]?.n).toBe(3);
  }, 240_000);
});

describe('describeLlmFailure', () => {
  test('a code field holding free text is dropped, and an error that never reached a provider says so', () => {
    const chatty = Object.assign(new Error('x'), { statusCode: 400, responseBody: JSON.stringify({ error: { code: 'you asked: a secret', type: 'invalid_request_error' } }) });
    expect(describeLlmFailure(new AIConfigError('m', 'fix it', chatty), 'provider_error')).toEqual({ reason: 'HTTP 400 invalid_request_error', code: 'invalid_request_error', status: 400, fix: 'fix it' });
    expect(describeLlmFailure(new AIConfigError('no key'), 'provider_error').reason).toBe('model_not_configured');
    expect(describeLlmFailure(new Error('fetch failed'), 'network').reason).toBe('network');
  });
  test('an answered think is not an error', () => {
    expect(thinkNoAnswerError({ modelUsed: MODEL, pagesGathered: 1, takesGathered: 0 })).toBeNull();
  });
});
