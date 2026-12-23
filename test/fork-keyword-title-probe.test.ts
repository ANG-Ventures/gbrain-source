/**
 * Fork (t_1c7b1dce): on PGLite a keyword search whose words start no page title runs without the title-prefix arm, whose
 * planning cost took the nightly freshness gate's PGLite cell from 592 to 1330 ms. Result parity on real title matches is
 * test/search/keyword-title-prefix-and-as-isolation.test.ts.
 */
import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { countKeywordPages, searchKeywordPages } from '../src/core/engine-sql/keyword-pages.ts';
import type { ScopedRead } from '../src/core/engine-sql/brands.ts';
import { PGLiteEngine } from '../src/core/pglite-engine.ts';
import type { SearchOpts } from '../src/core/types.ts';

function recorder(titleHit: boolean) {
  const sql: string[] = [];
  const exec = { unsafe: async (text: string) => { sql.push(text); return { rows: text.startsWith('SELECT 1 FROM pages') && titleHit ? [{ one: 1 }] : [] }; } } as unknown as ScopedRead;
  return { sql, scoped: <T>(read: (e: ScopedRead) => Promise<T>) => read(exec) };
}

for (const [titleHit, probing, probes, armed] of [[false, true, 1, 0], [true, true, 1, 2], [false, false, 0, 2]] as const) {
  test(`title match ${titleHit}, probing ${probing}: ${probes} probe(s), the arm in ${armed} of the 2 reads`, async () => {
    const { sql, scoped } = recorder(titleHit);
    const opts: SearchOpts = { sourceId: 'default', titlePrefix: true };
    const dialect = probing ? { titleProbes: new WeakMap() } : {};
    await Promise.all([
      searchKeywordPages(scoped, 'zebra crossing', opts, { limit: 5 }, dialect),
      countKeywordPages(scoped, 'zebra crossing', opts, dialect),
    ]);
    const probed = sql.filter(s => s.startsWith('SELECT 1 FROM pages'));
    expect(probed).toHaveLength(probes);
    const reads = sql.filter(s => !probed.includes(s));
    expect(reads).toHaveLength(2);
    expect(reads.filter(s => s.includes('p.title ILIKE'))).toHaveLength(armed);
  });
}

for (const pageJoinOnly of [true, false]) {
  test(`pageJoinOnly ${pageJoinOnly}: the reads ${pageJoinOnly ? 'leave out' : 'carry'} the broad-scope check and its second plan`, async () => {
    const { sql, scoped } = recorder(false);
    const opts: SearchOpts = { sourceId: 'default' };
    await searchKeywordPages(scoped, 'zebra crossing', opts, { limit: 5 }, { pageJoinOnly });
    await countKeywordPages(scoped, 'zebra crossing', opts, { pageJoinOnly });
    expect(sql.map(s => s.includes('generate_series'))).toEqual([!pageJoinOnly, !pageJoinOnly]);
  });
}

describe('PGLite session', () => {
  let engine: PGLiteEngine;
  beforeAll(async () => {
    engine = new PGLiteEngine();
    await engine.connect({});
    await engine.initSchema();
  }, 60_000);
  afterAll(async () => { await engine.disconnect(); });

  test('caps the GIN pending list, which every title lookup reads whole', async () => {
    expect(await engine.executeRaw<{ v: string }>(`SELECT current_setting('gin_pending_list_limit') AS v`)).toEqual([{ v: '128kB' }]);
  });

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
