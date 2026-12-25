/**
 * A think that no model answered (a refused or failed call, an unusable model, an empty reply) is an error to its
 * caller, never a success carrying a stub. The text names the HTTP status and the provider's error code only: provider
 * messages can echo the prompt.
 */
import { AIConfigError, readProviderFailureSignals, wrappedErrorLayers } from '../ai/errors.ts';
import { opError, type OperationError } from '../ops/contract.ts';

export interface ThinkNoAnswer {
  /** Status and code, e.g. `HTTP 400 model_retired`; no provider or prompt text. */
  reason: string;
  /** gbrain's own recovery text, when the failure carried one. */
  fix?: string;
}

/** An identifier, so free text a provider puts in a code field is dropped. */
const CODE_RE = /^[A-Za-z][A-Za-z0-9_.-]{0,63}$/;

function providerErrorCode(e: unknown): string | undefined {
  for (const layer of wrappedErrorLayers(e)) {
    if (typeof layer.responseBody !== 'string') continue;
    let error: { code?: unknown; type?: unknown } | undefined;
    // silent-read-ok: a body that is not JSON carries no code; the HTTP status still names the refusal
    try { error = JSON.parse(layer.responseBody)?.error; } catch { continue; }
    for (const code of [error?.code, error?.type]) if (typeof code === 'string' && CODE_RE.test(code)) return code;
  }
  return readProviderFailureSignals(e).codes.find(code => CODE_RE.test(code));
}

/** Status and code of a failed model call; `failureClass` stands in for a missing code. */
export function describeLlmFailure(e: unknown, failureClass: string): ThinkNoAnswer & { status?: number; code: string } {
  const { status } = readProviderFailureSignals(e);
  const code = providerErrorCode(e) ?? (e instanceof AIConfigError && status === undefined ? 'model_not_configured' : failureClass);
  return { reason: status === undefined ? code : `HTTP ${status} ${code}`, code, ...(status !== undefined ? { status } : {}),
    ...(e instanceof AIConfigError && e.fix ? { fix: e.fix } : {}) };
}

/** The error a think caller gets when no model answered; null when one did, or on a keyless brain (its own documented result). */
export function thinkNoAnswerError(result: { no_answer?: ThinkNoAnswer; modelUsed: string; pagesGathered: number; takesGathered: number }): OperationError | null {
  if (!result.no_answer) return null;
  return opError('unavailable',
    `think got no answer from ${result.modelUsed}: ${result.no_answer.reason}. ${result.pagesGathered} pages and ${result.takesGathered} takes were gathered; nothing was synthesized.`,
    `${result.no_answer.fix ? `${result.no_answer.fix} ` : ''}The think model comes from the config key models.think, then models.default; \`gbrain models\` on the brain host shows it.`);
}
