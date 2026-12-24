/**
 * `search.caller_budget_ms` and the length cap on the keyword and title arms (src/core/search/caller-budget.ts).
 *
 * Protects: a caller with a budget gets its fused results when reranking would run past its time, other callers are
 * reranked as before, and a budget timeout is not logged as a reranker failure. Fails if the deadline is not passed
 * from the op to the rerank stage, if the call is not cut, or if a long query reaches the lexical arms whole.
 * Serial: configures the process-wide gateway and holds the system clock.
 */
import { afterAll, afterEach, beforeAll, describe, expect, setSystemTime, spyOn, test } from 'bun:test';
import { existsSync, mkdtempSync, readdirSync, rmSync } from 'fs';
import { tmpdir } from 'os';
import { join } from 'path';
import type { HybridSearchMeta, SearchResult } from '../src/core/types.ts';
import { hybridSearch } from '../src/core/search/hybrid.ts';
import {
  CALLER_BUDGET_CONFIG_KEY, LEXICAL_QUERY_MAX_CHARS, MIN_RERANK_WINDOW_MS, POST_RERANK_RESERVE_MS,
  callerDeadline, capLexicalQuery, cutByCallerBudget, parseCallerBudgets, rerankWindow,
} from '../src/core/search/caller-budget.ts';
import { configureGateway, resetGateway, __setEmbedTransportForTests, __setRerankTransportForTests } from '../src/core/ai/gateway.ts';
import { operations } from '../src/core/operations.ts';
import { PGLiteEngine } from '../src/core/pglite-engine.ts';
import { installFixtureChunks } from './helpers/page-projection.ts';

describe('parseCallerBudgets', () => {
  test('keeps positive numbers, floors them, drops the rest', () => {
    expect([...parseCallerBudgets('{"acme-example":12000.7,"x":0,"y":-5,"z":"9","w":null,"v":0.5}')]).toEqual([['acme-example', 12000]]);
  });
  test('anything but a JSON object is no budget', () => {
    for (const raw of [null, '', 'not json', '[1,2]', '12000']) expect(parseCallerBudgets(raw).size).toBe(0);
  });
  test('a client named like an Object member has no budget', () => {
    expect(parseCallerBudgets('{"acme-example":12000}').get('constructor')).toBeUndefined();
  });
});

describe('rerankWindow', () => {
  const now = 1_000_000;
  test('no deadline: timeout unchanged, not capped', () => {
    expect(rerankWindow(undefined, 30_000, now)).toEqual({ skip: false, timeoutMs: 30_000, budgetCapped: false });
  });
  test('plenty of budget: provider timeout stands', () => {
    expect(rerankWindow(now + 60_000, 30_000, now)).toEqual({ skip: false, timeoutMs: 30_000, budgetCapped: false });
  });
  test('budget shorter than the provider timeout: capped to what is left minus the reserve', () => {
    expect(rerankWindow(now + 5_000, 30_000, now)).toEqual({
      skip: false, timeoutMs: 5_000 - POST_RERANK_RESERVE_MS, budgetCapped: true,
    });
  });
  test('less than the minimum window left (or already past): skip', () => {
    expect(rerankWindow(now + POST_RERANK_RESERVE_MS + MIN_RERANK_WINDOW_MS - 1, 30_000, now)).toEqual({ skip: true });
    expect(rerankWindow(now - 1, 30_000, now)).toEqual({ skip: true });
  });
});

describe('capLexicalQuery', () => {
  test('short queries pass through unchanged', () => {
    expect(capLexicalQuery('kitchen lights')).toBe('kitchen lights');
    const exact = 'a'.repeat(LEXICAL_QUERY_MAX_CHARS);
    expect(capLexicalQuery(exact)).toBe(exact);
  });
  test('long queries are cut at a word boundary within the cap', () => {
    const long = Array.from({ length: 2000 }, (_, i) => `word${i}`).join(' ');
    const cut = capLexicalQuery(long);
    expect(cut.length).toBeLessThanOrEqual(LEXICAL_QUERY_MAX_CHARS);
    expect(cut.length).toBeGreaterThan(LEXICAL_QUERY_MAX_CHARS * 0.8);
    expect(long.startsWith(cut)).toBe(true);
    expect(long[cut.length]).toBe(' ');
  });
  test('one unbroken token longer than the cap is hard-cut', () => {
    expect(capLexicalQuery('x'.repeat(5000))).toHaveLength(LEXICAL_QUERY_MAX_CHARS);
  });
  test('a quoted phrase at the cut is dropped whole, with its minus sign', () => {
    const words = 'word '.repeat(396); // 1980 characters
    expect(capLexicalQuery(`${words}-"left out phrase that crosses the cut" tail`)).toBe(words.trim());
  });
  test('never ends in half an emoji', () => {
    expect(capLexicalQuery('x'.repeat(LEXICAL_QUERY_MAX_CHARS - 1) + '\u{1F680}'.repeat(5)).isWellFormed()).toBe(true);
  });
});

test('cutByCallerBudget marks only a budget cut (such a result is not cached)', () => {
  expect(cutByCallerBudget([{ stage: 'rerank_budget', reason: 'timeout' }])).toBe(true);
  expect(cutByCallerBudget([{ stage: 'rerank_failed', reason: 'timeout' }])).toBe(false);
  expect(cutByCallerBudget(undefined)).toBe(false);
});

let engine: PGLiteEngine;
let tmpHome: string;
const savedGbrainHome = process.env.GBRAIN_HOME;
const savedAuditDir = process.env.GBRAIN_AUDIT_DIR;

function configure(rerankKey: Record<string, string> = { VOYAGE_API_KEY: 'pa-fake' }): void {
  resetGateway();
  configureGateway({
    embedding_model: 'openai:text-embedding-3-large',
    embedding_dimensions: 1536,
    env: { OPENAI_API_KEY: 'sk-fake', ...rerankKey },
  });
  __setEmbedTransportForTests((async (args: any) => ({
    embeddings: Array.from({ length: args.values.length }, () => Array.from({ length: 1536 }, () => 0.1)),
  })) as any);
}

/** A reranker that answers after `delayMs`, or rejects as soon as the caller aborts. */
function slowReranker(delayMs: number, calls: { n: number; aborted?: number }) {
  return async (_url: unknown, init?: RequestInit) => {
    calls.n++;
    const body = JSON.parse(String(init?.body ?? '{}'));
    const n = Array.isArray(body.documents) ? body.documents.length : 0;
    await new Promise<void>((resolve, reject) => {
      const t = setTimeout(resolve, delayMs);
      init?.signal?.addEventListener('abort', () => { calls.aborted = (calls.aborted ?? 0) + 1; clearTimeout(t); reject(new DOMException('aborted', 'AbortError')); });
    });
    return new Response(
      JSON.stringify({ results: Array.from({ length: n }, (_, i) => ({ index: i, relevance_score: 0.9 - i * 0.1 })) }),
      { status: 200, headers: { 'content-type': 'application/json' } },
    );
  };
}

function failureAuditFiles(): string[] {
  const dir = process.env.GBRAIN_AUDIT_DIR!;
  return existsSync(dir) ? readdirSync(dir).filter((f) => f.startsWith('rerank-failures')) : [];
}

beforeAll(async () => {
  tmpHome = mkdtempSync(join(tmpdir(), 'gbrain-caller-budget-'));
  process.env.GBRAIN_HOME = tmpHome;
  process.env.GBRAIN_AUDIT_DIR = join(tmpHome, 'audit');
  engine = new PGLiteEngine();
  await engine.connect({});
  await engine.initSchema();
  for (const [slug, title, type] of [
    ['alice-foo', 'Alice Foo', 'person'],
    ['bob-bar', 'Bob Bar', 'company'],
    ['carol-baz', 'Carol Baz', 'note'],
  ] as const) {
    const truth = `${title} is a builder shipping reranker plumbing.`;
    await engine.putPage(slug, { type, title, compiled_truth: truth });
    await installFixtureChunks(engine, slug, [{ chunk_index: 0, chunk_text: truth, chunk_source: 'compiled_truth' }]);
  }
});

afterEach(() => {
  __setRerankTransportForTests(null);
  setSystemTime();
});

afterAll(async () => {
  __setEmbedTransportForTests(null);
  __setRerankTransportForTests(null);
  resetGateway();
  if (savedGbrainHome === undefined) delete process.env.GBRAIN_HOME;
  else process.env.GBRAIN_HOME = savedGbrainHome;
  if (savedAuditDir === undefined) delete process.env.GBRAIN_AUDIT_DIR;
  else process.env.GBRAIN_AUDIT_DIR = savedAuditDir;
  try { await engine.disconnect(); } catch { /* ignore */ }
  try { rmSync(tmpHome, { recursive: true, force: true }); } catch { /* ignore */ }
});

async function run(deadlineAt?: number): Promise<{ results: SearchResult[]; meta: HybridSearchMeta; ms: number }> {
  let meta: HybridSearchMeta | undefined;
  const t0 = Date.now();
  const results = await hybridSearch(engine, 'builder', {
    limit: 5, ...(deadlineAt !== undefined ? { deadlineAt } : {}), onMeta: (m) => { meta = m; },
  });
  if (!meta) throw new Error('onMeta never fired');
  return { results, meta, ms: Date.now() - t0 };
}

describe('hybridSearch with a caller deadline', () => {
  test('no deadline: a slow reranker still runs to completion (behavior unchanged)', async () => {
    configure();
    const calls = { n: 0 };
    __setRerankTransportForTests(slowReranker(400, calls) as any);
    const { results, meta } = await run();
    expect(calls.n).toBe(1);
    expect(results[0]!.rerank_score).toBe(0.9);
    expect((meta.degraded ?? []).some((d) => d.stage === 'rerank_budget')).toBe(false);
  });

  test('deadline shorter than the reranker: cut at the budget, RRF order back, stamped timeout, no failure audit', async () => {
    configure();
    const calls: { n: number; aborted?: number } = { n: 0 };
    __setRerankTransportForTests(slowReranker(5_000, calls) as any);
    const before = failureAuditFiles().length;
    // The clock is held, so a slow runner cannot spend the 1200 ms before the rerank stage; timers still run.
    const now = Date.now();
    setSystemTime(new Date(now));
    let got: Awaited<ReturnType<typeof run>>;
    try { got = await run(now + 1_200); } finally { setSystemTime(); }
    const { results, meta } = got;
    expect(calls.n).toBe(1);
    expect(results.length).toBeGreaterThan(0);
    expect(results.every((r) => r.rerank_score === undefined)).toBe(true);
    expect(meta.degraded ?? []).toContainEqual({ stage: 'rerank_budget', reason: 'timeout' });
    // Cut at the budget: the 5000 ms reranker was aborted, it did not answer.
    expect(calls.aborted).toBe(1);
    expect(failureAuditFiles().length).toBe(before);
  });

  test('a reranker that times out on its own, inside the budget, is still an audited failure', async () => {
    configure();
    __setRerankTransportForTests(slowReranker(5_000, { n: 0 }) as any);
    let meta: HybridSearchMeta | undefined;
    await hybridSearch(engine, 'builder', {
      limit: 5, deadlineAt: Date.now() + 600_000, onMeta: (m) => { meta = m; },
      reranker: { enabled: true, topNIn: 5, topNOut: null, timeoutMs: 20 },
    });
    expect(meta!.degraded ?? []).toContainEqual({ stage: 'rerank_failed', reason: 'timeout' });
    expect(cutByCallerBudget(meta!.degraded)).toBe(false);
    expect(failureAuditFiles().length).toBe(1);
  });

  test('a long query reaches the keyword and title arms cut to the cap', async () => {
    configure();
    __setRerankTransportForTests(slowReranker(1, { n: 0 }) as any);
    const long = Array.from({ length: 1200 }, (_, i) => `word${i}`).join(' ');
    const seen: Record<'keyword' | 'title', string[]> = { keyword: [], title: [] };
    const kw = spyOn(engine, 'searchKeyword').mockImplementation(async (q, o) => { if (!o?.orFill) seen.keyword.push(q); return []; });
    const ti = spyOn(engine, 'searchTitles').mockImplementation(async (q) => { seen.title.push(q); return []; });
    try { await hybridSearch(engine, long, { limit: 5, expansion: false }); } finally { kw.mockRestore(); ti.mockRestore(); }
    expect(seen.keyword[0]).toBe(capLexicalQuery(long));
    expect(seen.title[0]).toBe(capLexicalQuery(long));
  });

  test('deadline already spent: reranker not called, stamped budget_exhausted', async () => {
    configure();
    const calls = { n: 0 };
    __setRerankTransportForTests(slowReranker(10, calls) as any);
    const { results, meta } = await run(Date.now() - 1);
    expect(calls.n).toBe(0);
    expect(results.length).toBeGreaterThan(0);
    expect(meta.degraded ?? []).toContainEqual({ stage: 'rerank_budget', reason: 'budget_exhausted' });
  });

  test('no reranker key: reported as skipped, not as a budget cut', async () => {
    configure({});
    const { meta } = await run(Date.now() - 1);
    expect(cutByCallerBudget(meta.degraded)).toBe(false);
  });
});

describe('search and query ops', () => {
  test('callerDeadline reads the budget of this caller only', async () => {
    await engine.setConfig(CALLER_BUDGET_CONFIG_KEY, '{"acme-example":12000}');
    expect(await callerDeadline(engine, 'acme-example', 1_000)).toEqual({ deadlineAt: 13_000 });
    expect(await callerDeadline(engine, 'other-client', 1_000)).toEqual({});
    expect(await callerDeadline(engine, undefined, 1_000)).toEqual({});
    await engine.setConfig(CALLER_BUDGET_CONFIG_KEY, 'garbage');
    expect(await callerDeadline(engine, 'acme-example', 1_000)).toEqual({});
    await engine.unsetConfig(CALLER_BUDGET_CONFIG_KEY);
  });

  for (const name of ['search', 'query']) {
    test(`${name}: the caller with a budget gets fused results, another caller is reranked`, async () => {
      const op = operations.find((o) => o.name === name)!;
      const ctxFor = (clientName: string) => ({
        engine, config: {}, logger: console, dryRun: false, remote: false, sourceId: 'default',
        auth: { token: 't', clientId: `id-${clientName}`, clientName, scopes: ['read'] },
      }) as any;
      configure();
      // 1 ms is gone before the rerank stage.
      await engine.setConfig(CALLER_BUDGET_CONFIG_KEY, '{"acme-example":1}');
      const calls = { n: 0 };
      __setRerankTransportForTests(slowReranker(1, calls) as any);
      const params = { query: 'builder shipping', limit: 3, expand: false };
      const budgeted = (await op.handler(ctxFor('acme-example'), params)) as SearchResult[];
      expect(budgeted.length).toBeGreaterThan(0);
      expect(calls.n).toBe(0);
      expect(budgeted.every((r) => r.rerank_score === undefined)).toBe(true);
      const other = (await op.handler(ctxFor('other-client'), params)) as SearchResult[];
      expect(calls.n).toBe(1);
      expect(other[0]!.rerank_score).toBe(0.9);
      await engine.unsetConfig(CALLER_BUDGET_CONFIG_KEY);
    });
  }
});
