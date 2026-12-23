/**
 * Page-grain keyword reads for `search` (Cat 40 Hard F2): the strict match
 * count and the keyword-mode page query, one implementation for both
 * engines. The statements build in `src/core/search/keyword-statement.ts`
 * from one WHERE builder; this module runs them through the engine's scoped
 * read (Postgres: `withScopedReadTransaction`, so RLS scope binding and
 * `SET LOCAL` settings stay transaction-scoped; PGLite brands its own
 * executor). Neither read retries with OR-of-terms: they report the strict
 * match set only.
 */
import type { SearchOpts, SearchResult } from '../types.ts';
import { rowToSearchResult } from '../utils.ts';
import { buildKeywordCountStatement, buildKeywordHandlePagesStatement, buildKeywordPagesStatement, type KeywordChunkFtsDialect, type KeywordPageWindow, type KeywordPlanOpts } from '../search/keyword-statement.ts';
import { titleProbeStatement } from '../search/keyword-title-prefix.ts';
import type { ScopedRead } from './brands.ts';
import type { ScopedReadRunner } from './cjk-search.ts';

/**
 * Engine session settings: Postgres bounds each read with a statement timeout and runs it at the keyword
 * statement's work_mem (KEYWORD_STATEMENT_SETTINGS: at the 4 MB default a common term's bitmap went lossy and
 * its sort spilled to disk); PGLite has neither.
 * `chunkFts` probes Postgres `chunk_fts` readiness inside the bounded transaction (matching `titles.ts`
 * `chunkManifest` so no statement ever runs before `statement_timeout` is bound); PGLite leaves it unset.
 */
export interface KeywordPagesDialect extends KeywordPlanOpts {
  statementTimeout?: string;
  statementSettings?: Readonly<Record<string, string>>;
  preferIndex?: boolean;
  chunkFts?: (exec: ScopedRead) => Promise<KeywordChunkFtsDialect | undefined>;
  peekChunkFts?: KeywordChunkFtsDialect;
  /** PGLite: the engine's title probes in flight; set, a read leaves the title-prefix arm out when no title matches (`dropIdleTitleArm`). */
  titleProbes?: TitleProbes;
}

function parseTimeoutMs(raw: string): number {
  const m = /^(\d+)\s*(ms|s)?$/i.exec(raw.trim());
  return m ? Number(m[1]) * (m[2]?.toLowerCase() === 's' ? 1000 : 1) : Infinity;
}

/** Toggle transaction-local `enable_seqscan` around `fn` and restore its previous value (safe inside caller transactions). */
async function runWithSeqscanAdjustment<T>(
  exec: ScopedRead,
  adjust: boolean,
  target: 'on' | 'off',
  fn: () => Promise<T>,
): Promise<T> {
  if (!adjust) return fn();
  const prevRow = (await exec.unsafe<{ v: string | null }>(`SELECT current_setting('enable_seqscan', true) AS v`, [])).rows[0];
  const prev = prevRow?.v ?? 'on';
  await exec.unsafe(`SELECT set_config('enable_seqscan', $1, true)`, [target]);
  try {
    return await fn();
  } finally {
    // silent-read-ok: best-effort restore on exit; no-op when the transaction already aborted
    await exec.unsafe(`SELECT set_config('enable_seqscan', $1, true)`, [prev]).catch(() => {});
  }
}

/** By the opts object: `readKeywordPage` starts the count and the page read together with the same one, so they share a probe. */
export type TitleProbes = WeakMap<SearchOpts, { query: string; hit: Promise<boolean> }>;

/**
 * The title-prefix arm repeats the whole page filter, and PGLite plans every statement from scratch: on a 10,000-page
 * brain the arm took a keyword search from 13 to 52 ms, on the connection a sync shares. The probe is the arm's own title
 * predicate without its filters, so no row here means the arm has none.
 */
async function dropIdleTitleArm(scoped: ScopedReadRunner, query: string, opts: SearchOpts | undefined, probes: TitleProbes | undefined): Promise<SearchOpts | undefined> {
  const statement = probes && opts?.titlePrefix ? titleProbeStatement(query) : null;
  if (!probes || !opts || !statement) return opts;
  let probe = probes.get(opts);
  if (probe?.query !== query) {
    probe = { query, hit: scoped(async exec => (await exec.unsafe(statement.sql, statement.params)).rows.length > 0) };
    probes.set(opts, probe);
  }
  try {
    return await probe!.hit ? opts : { ...opts, titlePrefix: false };
  } finally {
    if (probes.get(opts) === probe) probes.delete(opts);
  }
}

/** Distinct pages matching the strict keyword query, at most KEYWORD_COUNT_CAP + 1. */
export async function countKeywordPages(
  scoped: ScopedReadRunner, query: string, opts: SearchOpts | undefined, dialect: KeywordPagesDialect & { timeoutMs?: number },
): Promise<number> {
  opts = await dropIdleTitleArm(scoped, query, opts, dialect.titleProbes);
  const initial = buildKeywordCountStatement(query, opts, dialect.peekChunkFts, dialect);
  if (!initial) return 0;
  // A caller's bound (the wait left for a count) only shortens the configured keyword statement timeout, never lengthens it.
  const timeout = dialect.statementTimeout && dialect.timeoutMs
    ? `${Math.max(1, Math.min(Math.floor(dialect.timeoutMs), parseTimeoutMs(dialect.statementTimeout)))}ms` : dialect.statementTimeout;
  const wantSeqscanOff = Boolean(dialect.preferIndex && (initial.chunkDriven || initial.preferIndex));
  const settings = timeout
    ? { statement_timeout: timeout, ...dialect.statementSettings, ...(wantSeqscanOff ? { enable_seqscan: 'off' } : {}) }
    : undefined;
  const rows = await scoped(async exec => {
    const cf = dialect.chunkFts ? await dialect.chunkFts(exec) : dialect.peekChunkFts;
    const statement = cf?.indexMode === dialect.peekChunkFts?.indexMode ? initial : buildKeywordCountStatement(query, opts, cf, dialect);
    if (!statement) return [];
    const actualSeqscanOff = Boolean(dialect.preferIndex && (statement.chunkDriven || statement.preferIndex));
    return runWithSeqscanAdjustment(
      exec,
      Boolean(timeout) && actualSeqscanOff !== wantSeqscanOff,
      actualSeqscanOff ? 'off' : 'on',
      async () => (await exec.unsafe<{ n: number }>(statement.sql, statement.params)).rows,
    );
  }, settings);
  return Number(rows[0]?.n ?? 0);
}

/** One window of matching pages (best chunk each) in (score DESC, page_id ASC) order. */
export async function searchKeywordPages(
  scoped: ScopedReadRunner, query: string, opts: SearchOpts | undefined, page: KeywordPageWindow, dialect: KeywordPagesDialect,
): Promise<SearchResult[]> {
  const armed = await dropIdleTitleArm(scoped, query, opts, dialect.titleProbes);
  return readPages(scoped, cf => buildKeywordPagesStatement(query, armed, page, cf, dialect), dialect);
}

/** GBRA-108: the pages the query's slug handles name (search/keyword-handles.ts), best chunk each; the keyword arm's rows for them. */
export async function searchHandlePages(
  scoped: ScopedReadRunner, query: string, handles: readonly string[], opts: SearchOpts | undefined, limit: number, dialect: KeywordPagesDialect,
): Promise<SearchResult[]> {
  return readPages(scoped, cf => buildKeywordHandlePagesStatement(query, handles, opts, limit, cf), dialect);
}

async function readPages(
  scoped: ScopedReadRunner,
  build: (cf: KeywordChunkFtsDialect | undefined) => { sql: string; params: unknown[]; chunkDriven?: boolean; preferIndex?: boolean } | null,
  dialect: KeywordPagesDialect,
): Promise<SearchResult[]> {
  const initial = build(dialect.peekChunkFts);
  if (!initial) return [];
  const wantSeqscanOff = Boolean(dialect.preferIndex && (initial.chunkDriven || initial.preferIndex));
  const settings = dialect.statementTimeout
    ? { statement_timeout: dialect.statementTimeout, ...dialect.statementSettings, ...(wantSeqscanOff ? { enable_seqscan: 'off' } : {}) }
    : undefined;
  const rows = await scoped(async exec => {
    const cf = dialect.chunkFts ? await dialect.chunkFts(exec) : dialect.peekChunkFts;
    const statement = cf?.indexMode === dialect.peekChunkFts?.indexMode ? initial : build(cf);
    if (!statement) return [];
    const actualSeqscanOff = Boolean(dialect.preferIndex && (statement.chunkDriven || statement.preferIndex));
    return runWithSeqscanAdjustment(
      exec,
      Boolean(dialect.statementTimeout) && actualSeqscanOff !== wantSeqscanOff,
      actualSeqscanOff ? 'off' : 'on',
      async () => (await exec.unsafe(statement.sql, statement.params)).rows,
    );
  }, settings);
  return rows.map(rowToSearchResult);
}
