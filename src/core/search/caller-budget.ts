/**
 * Per-caller search time budget (`search.caller_budget_ms`).
 *
 * A client that gives up after a fixed time gets nothing when reranking runs long, although the fused order was
 * ready before the reranker was called. With a budget, the `search` and `query` ops hand hybridSearch an absolute
 * deadline: the reranker call is cut to the time left, or skipped when too little is left, and the fused order is
 * returned, stamped `rerank_budget` in the degraded stages. Only reranking is bounded; retrieval is not stopped.
 *
 *   gbrain config set search.caller_budget_ms '{"acme-example":12000}'
 *
 * Keys are client names (`AuthInfo.clientName`). Values are milliseconds from the start of the op. A caller without
 * an entry, an unreadable setting and a value that is not a positive number all mean no budget.
 */
import type { BrainEngine } from '../engine.ts';
import { rethrowCapabilityRefusal } from '../engine-capability-refusal.ts';
import { truncateUtf8 } from '../text-safe.ts';
import type { DegradedStageEntry } from '../types.ts';

export const CALLER_BUDGET_CONFIG_KEY = 'search.caller_budget_ms';

/**
 * Longest text the keyword and title arms search for. The match cost grows with the number of distinct words, so a
 * pasted log can run into the statement timeout and return nothing. The vector arm and the reranker see the full text.
 */
export const LEXICAL_QUERY_MAX_CHARS = 2000;

/** Cut `query` to LEXICAL_QUERY_MAX_CHARS, at the last whitespace when one is near, never inside a trailing quoted phrase. */
export function capLexicalQuery(query: string): string {
  if (query.length <= LEXICAL_QUERY_MAX_CHARS) return query;
  const near = LEXICAL_QUERY_MAX_CHARS * 0.8;
  let cut = truncateUtf8(query, LEXICAL_QUERY_MAX_CHARS);
  // Half of `-"two words"` would exclude every page that holds "two", so an open phrase near the cut goes whole.
  const quote = cut.lastIndexOf('"');
  if (quote > near && cut.split('"').length % 2 === 0) return cut.slice(0, quote).replace(/[\s-]+$/, '');
  const space = cut.search(/\s\S*$/);
  if (space > near) cut = cut.slice(0, space);
  return cut;
}

/** Smallest rerank window worth opening; below it the reranker is skipped. */
export const MIN_RERANK_WINDOW_MS = 300;
/** Time kept back for the stages after reranking. */
export const POST_RERANK_RESERVE_MS = 250;

export function parseCallerBudgets(raw: string | null | undefined): Map<string, number> {
  const out = new Map<string, number>();
  if (!raw) return out;
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return out;
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return out;
  for (const [name, ms] of Object.entries(parsed)) {
    if (typeof ms === 'number' && Number.isFinite(ms) && ms >= 1) out.set(name, Math.floor(ms));
  }
  return out;
}

/** The absolute deadline (`deadlineAt`, Date.now() ms) of this caller's search; `{}` = no budget. */
export async function callerDeadline(
  engine: BrainEngine,
  callerName: string | null | undefined,
  startedAt: number,
): Promise<{ deadlineAt?: number }> {
  if (!callerName) return {};
  try {
    const budgetMs = parseCallerBudgets(await engine.getConfig(CALLER_BUDGET_CONFIG_KEY)).get(callerName);
    return budgetMs === undefined ? {} : { deadlineAt: startedAt + budgetMs };
  } catch (err) { // silent-read-ok: an unreadable budget means no budget, so the search runs as it does without the setting
    rethrowCapabilityRefusal(err);
    return {};
  }
}

export type RerankWindow = { skip: true } | { skip: false; timeoutMs: number | undefined; budgetCapped: boolean };

/** What the reranker may do before `deadlineAt`: nothing, its own timeout, or a timeout cut to the time left. */
export function rerankWindow(deadlineAt: number | undefined, timeoutMs: number | undefined, now: number = Date.now()): RerankWindow {
  if (deadlineAt === undefined) return { skip: false, timeoutMs, budgetCapped: false };
  const left = deadlineAt - now - POST_RERANK_RESERVE_MS;
  if (left < MIN_RERANK_WINDOW_MS) return { skip: true };
  if (timeoutMs !== undefined && timeoutMs <= left) return { skip: false, timeoutMs, budgetCapped: false };
  return { skip: false, timeoutMs: Math.floor(left), budgetCapped: true };
}

/** A result the budget left un-reranked. It is never cached: the budget is one caller's, a cache row is everyone's. */
export function cutByCallerBudget(degraded: readonly DegradedStageEntry[] | undefined): boolean {
  return (degraded ?? []).some((d) => d.stage === 'rerank_budget');
}
