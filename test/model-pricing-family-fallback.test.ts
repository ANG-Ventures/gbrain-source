/**
 * model-pricing family fallback — a new version of a listed family prices
 * without a new row. An id with no exact row takes the newest listed row of
 * the same vendor + family word (a pure lookup: no log, no state), and never
 * becomes eligible for tier ranking (rankers read exact rows only).
 */
import { describe, test, expect, spyOn } from 'bun:test';
import { CANONICAL_PRICING, canonicalLookup, canonicalExactLookup } from '../src/core/model-pricing.ts';
import { rankOpenAIChatModels } from '../src/core/ai/openai-latest.ts';
import { estimateChatCostUsd } from '../src/core/ai/chat-usage.ts';

const ACCOUNT = ['gpt-6.2-sol', 'gpt-6.1-terra', 'gpt-6-luna', 'gpt-6.3-astra', 'gpt-9.1-astra', 'gpt-9.1-sol'];
const TIERS = {
  utility: 'openai:gpt-6-luna',
  reasoning: 'openai:gpt-6.1-terra',
  deep: 'openai:gpt-6.2-sol',
  subagent: 'openai:gpt-6.1-terra',
};

describe('canonicalLookup — family fallback', () => {
  test('an unlisted astra id prices at the newest listed astra row, silently', () => {
    expect(CANONICAL_PRICING['openai:gpt-9.1-astra']).toBeUndefined();
    const warn = spyOn(console, 'warn').mockImplementation(() => {});
    try {
      expect(canonicalLookup('openai:gpt-9.1-astra')).toEqual(CANONICAL_PRICING['openai:gpt-6.3-astra']);
      expect(canonicalLookup('openai:gpt-9.1-astra')).toEqual(CANONICAL_PRICING['openai:gpt-6.3-astra']);
      expect(estimateChatCostUsd('openai:gpt-9.1-astra', { input_tokens: 1e6, output_tokens: 1e6 })).toBe(48);
      expect(canonicalExactLookup('openai:gpt-9.1-astra')).toBeUndefined();
      expect(warn).not.toHaveBeenCalled();
    } finally {
      warn.mockRestore();
    }
  });

  test('an exact row always wins over the family', () => {
    expect(canonicalLookup('openai:gpt-6-astra')).toEqual({ input: 10, output: 50 });
    expect(canonicalLookup('anthropic:claude-opus-5')).toEqual(CANONICAL_PRICING['anthropic:claude-opus-5']);
  });

  test('anthropic families fall back to the newest listed version', () => {
    const warn = spyOn(console, 'warn').mockImplementation(() => {});
    try {
      expect(canonicalLookup('anthropic:claude-opus-6')).toEqual(CANONICAL_PRICING['anthropic:claude-opus-5-5']);
      expect(canonicalLookup('claude-haiku-6')).toEqual(CANONICAL_PRICING['anthropic:claude-haiku-5-5']);
    } finally {
      warn.mockRestore();
    }
  });

  test('a dated snapshot of a listed version takes that version, not the newest', () => {
    expect(CANONICAL_PRICING['anthropic:claude-sonnet-4-6-20250929']).toBeUndefined();
    expect(canonicalLookup('anthropic:claude-sonnet-4-6-20250929')).toEqual(CANONICAL_PRICING['anthropic:claude-sonnet-4-6']);
    expect(canonicalLookup('claude-sonnet-4-6-20250929')).toEqual(CANONICAL_PRICING['anthropic:claude-sonnet-4-6']);
    expect(CANONICAL_PRICING['anthropic:claude-sonnet-4-6']).toMatchObject({ input: 3, output: 15 });
  });

  test('no family, another vendor, or a router transport id still misses', () => {
    expect(canonicalLookup('openai:gpt-9.1')).toBeUndefined();
    expect(canonicalLookup('gpt-9.1-astra')).toBeUndefined(); // bare id = anthropic, no astra rows there
    expect(canonicalLookup('openrouter:anthropic/claude-opus-9')).toBeUndefined();
    expect(canonicalExactLookup('openai:gpt-9.1-astra')).toBeUndefined();
  });

  test('a fallback price never ranks an id: tiers unchanged', () => {
    const r = rankOpenAIChatModels(ACCOUNT);
    expect(r.tiers).toEqual(TIERS);
    expect(r.newestUnpriced).toBe('gpt-9.1-sol');
  });
});
