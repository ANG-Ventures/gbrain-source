/**
 * Fork: PGLite keyword reads plan the page-join form only. Upstream #11273's broad-scope check and the second form it
 * picks cost a keyword count 18 ms on PGLite's one connection and saved nothing there. Upstream's own title probe
 * (#14379) is covered by test/search/keyword-title-probe-7338.test.ts.
 */
import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { countKeywordPages, searchKeywordPages } from '../src/core/engine-sql/keyword-pages.ts';
import type { ScopedRead } from '../src/core/engine-sql/brands.ts';
import { PGLiteEngine } from '../src/core/pglite-engine.ts';
import type { SearchOpts } from '../src/core/types.ts';

function recorder() {
  const sql: string[] = [];
  const exec = { unsafe: async (text: string) => { sql.push(text); return { rows: [] }; } } as unknown as ScopedRead;
  return { sql, scoped: <T>(read: (e: ScopedRead) => Promise<T>) => read(exec) };
}

for (const pageJoinOnly of [true, false]) {
  test(`pageJoinOnly ${pageJoinOnly}: the reads ${pageJoinOnly ? 'leave out' : 'carry'} the broad-scope check and its second plan`, async () => {
    const { sql, scoped } = recorder();
    const opts: SearchOpts = { sourceId: 'default' };
    await searchKeywordPages(scoped, 'zebra crossing', opts, { limit: 5 }, { pageJoinOnly });
    await countKeywordPages(scoped, 'zebra crossing', opts, { pageJoinOnly });
    expect(sql.map(s => s.includes('generate_series'))).toEqual([!pageJoinOnly, !pageJoinOnly]);
  });
}

describe('PGLite engine', () => {
  let engine: PGLiteEngine;
  beforeAll(async () => {
    engine = new PGLiteEngine();
    await engine.connect({});
    await engine.initSchema();
  }, 60_000);
  afterAll(async () => { await engine.disconnect(); });

  test('its keyword reads take the one-plan statement', async () => {
    const sent: string[] = [];
    const db = engine.db as unknown as { query: (sql: string, ...rest: unknown[]) => unknown };
    const query = db.query;
    db.query = function (sql, ...rest) { sent.push(sql); return query.call(this, sql, ...rest); };
    try {
      expect(await engine.searchKeywordPages('zebra', { sourceId: 'default' }, { limit: 5 })).toEqual([]);
      expect(await engine.countKeywordPages('zebra', { sourceId: 'default' })).toBe(0);
    } finally { db.query = query; }
    const reads = sent.filter(s => s.includes('websearch_to_tsquery'));
    expect(reads).toHaveLength(2);
    expect(reads.some(s => s.includes('generate_series'))).toBe(false);
  });
});
