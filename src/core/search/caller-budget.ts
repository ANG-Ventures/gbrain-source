/**
 * Per-caller search budget (fork-local, ANG-Ventures t_b0ef077a).
 *
 * Why: a caller with a hard client deadline (the mem0 per-turn prefetch,
 * OAuth client `rail-prod`, cuts at 15 s and then drops the WHOLE answer)
 * was getting nothing when the reranker ran long. With a budget, the search
 * op hands hybridSearch an absolute deadline; the reranker call is capped to
 * the time left (or skipped when none is left) and the un-reranked top-k is
 * returned, stamped `rerank_budget` in meta.degraded.
 *
 * Config (DB plane, read per call, fail-open to "no budget"):
 *   gbrain config set search.caller_budget_ms '{"rail-prod":12000}'
 * Keys are OAuth client names (mcp_request_log.agent_name). Values are whole
 * milliseconds from op start; anything else is ignored.
 */
import type { BrainEngine } from '../engine.ts';
import { rethrowCapabilityRefusal } from '../engine-capability-refusal.ts';
import { LITERAL_QUERY_OPERATORS, isLiteralQueryOperators, literalQueryOperators, type ParsedQueryOperators } from './query-operators.ts';
import { parseAndValidateQueryOperators } from './operator-errors.ts';

export const CALLER_BUDGET_CONFIG_KEY = 'search.caller_budget_ms';

/**
 * Longest query text the lexical arms (chunk FTS + title FTS) see. The mem0 prefetch sends whole user turns
 * (pasted logs included); a 4.7k-8.8k-char turn compiles to a 1100-1900-node tsquery whose STRICT match alone
 * ran 8.2-15 s on the live brain (1.0M chunks) and hit the 8 s statement_timeout, so the arm returned nothing
 * after 8 s. 1939 chars ran 0.9 s. Vector + rerank still see the full text.
 */
export const LEXICAL_QUERY_MAX_CHARS = 2000;

/** Cut `query` to LEXICAL_QUERY_MAX_CHARS, at the last whitespace when one is near. */
export function capLexicalQuery(query: string): string {
  if (query.length <= LEXICAL_QUERY_MAX_CHARS) return query;
  const cut = query.slice(0, LEXICAL_QUERY_MAX_CHARS);
  const ws = cut.search(/\s\S*$/);
  return ws > LEXICAL_QUERY_MAX_CHARS * 0.8 ? cut.slice(0, ws) : cut;
}

/** Smallest rerank window worth opening; below it the reranker is skipped. */
export const MIN_RERANK_WINDOW_MS = 300;
/** Time kept back for the post-rerank stages (alias hop, exact tier, format). */
export const POST_RERANK_RESERVE_MS = 250;

export function parseCallerBudgets(raw: string | null | undefined): Record<string, number> {
  if (!raw) return {};
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return {};
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return {};
  const out: Record<string, number> = {};
  for (const [k, v] of Object.entries(parsed as Record<string, unknown>)) {
    if (typeof v === 'number' && Number.isFinite(v) && v > 0) out[k] = Math.floor(v);
  }
  return out;
}

/** Budget in ms for this caller, or undefined (no budget). Never throws. */
export async function resolveCallerBudgetMs(
  engine: BrainEngine,
  callerName: string | null | undefined,
): Promise<number | undefined> {
  if (!callerName) return undefined;
  try {
    const raw = await engine.getConfig(CALLER_BUDGET_CONFIG_KEY);
    return parseCallerBudgets(raw)[callerName];
  } catch (err) { // silent-read-ok: an unreadable budget row means no budget; the search runs unbudgeted as before the fork
    rethrowCapabilityRefusal(err);
    return undefined;
  }
}

/**
 * The absolute deadline (`deadlineAt`, Date.now() ms) for a caller's search, counted from now; `{}` = no budget.
 * A budgeted caller also reads its query as text: it sends whole user turns, so `-flag` or `path:` in a pasted log is
 * not an exclusion or a folder filter (upstream refuses the latter with invalid_params).
 */
export async function callerDeadline(
  engine: BrainEngine,
  callerName: string | null | undefined,
  startedAt: number = Date.now(),
): Promise<{ deadlineAt?: number }> {
  const budgetMs = await resolveCallerBudgetMs(engine, callerName);
  return budgetMs ? { deadlineAt: startedAt + budgetMs, ...LITERAL_QUERY_OPERATORS } : {};
}

/** The op's query operators: none for a budgeted caller (see callerDeadline), upstream's validated parse otherwise. */
export function callerQueryOperators(deadline: { deadlineAt?: number }, ...args: Parameters<typeof parseAndValidateQueryOperators>): ParsedQueryOperators {
  return isLiteralQueryOperators(deadline) ? literalQueryOperators(args[0]) : parseAndValidateQueryOperators(...args);
}

/**
 * What the reranker may do given an absolute deadline (Date.now() ms).
 * `skip`: no usable window left. Otherwise the capped timeout (never above
 * `timeoutMs`) and whether the cap came from the budget.
 */
export function rerankWindow(
  deadlineAt: number | undefined,
  timeoutMs: number | undefined,
  now: number = Date.now(),
): { skip: true } | { skip: false; timeoutMs: number | undefined; budgetCapped: boolean } {
  if (deadlineAt === undefined || !Number.isFinite(deadlineAt)) {
    return { skip: false, timeoutMs, budgetCapped: false };
  }
  const left = deadlineAt - now - POST_RERANK_RESERVE_MS;
  if (left < MIN_RERANK_WINDOW_MS) return { skip: true };
  if (timeoutMs !== undefined && timeoutMs <= left) {
    return { skip: false, timeoutMs, budgetCapped: false };
  }
  return { skip: false, timeoutMs: Math.floor(left), budgetCapped: true };
}
