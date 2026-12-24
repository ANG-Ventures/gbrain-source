/**
 * PGLite runs the strict keyword reads as the page join alone. The broad-scope check of #11266 and the chunk-driven plan it
 * can pick are there for large Postgres brains; PGLite would plan both on every read.
 */
import { afterAll, beforeAll, expect, test } from 'bun:test';
import { scopedRead } from '../../src/core/engine-sql/brands.ts';
import type { SqlExecutor } from '../../src/core/engine-sql/executor.ts';
import { countKeywordPages, searchKeywordPages, type KeywordPagesDialect } from '../../src/core/engine-sql/keyword-pages.ts';
import { importFromContent } from '../../src/core/import-file.ts';
import { serializeMarkdown } from '../../src/core/markdown.ts';
import { PGLiteEngine } from '../../src/core/pglite-engine.ts';
import type { SearchOpts } from '../../src/core/types.ts';

let engine: PGLiteEngine;
const statements: string[] = [];
const scopes: SearchOpts[] = [{ sourceId: 'default' }, { sourceIds: ['default'] }, { types: ['note'] }, { sourceId: 'default', types: ['note'] }]
  .map(scope => ({ ...scope, excludePrivate: true, requireSafeChunks: true, titlePrefix: true }));

beforeAll(async () => {
  engine = new PGLiteEngine();
  await engine.connect({});
  await engine.initSchema();
  const seed = (slug: string, type: string, title: string, body: string) =>
    importFromContent(engine, slug, serializeMarkdown({}, body, '', { type, title, tags: [] }), { noEmbed: true });
  await seed('notes/title-only', 'note', 'Cobalt relay runbook', 'Stage four signoff.');
  await seed('notes/body-only', 'note', 'Weekly notes', 'The zebra crossing opened.');
  await seed('notes/both', 'note', 'Zebra plan', 'A zebra plan for the spring.');
  await seed('people/other-type', 'person', 'Dana Example', 'Dana drew the zebra crossing.');
  const db = engine.db;
  const query = db.query.bind(db);
  db.query = ((sql: string, ...rest: unknown[]) => { statements.push(sql); return (query as (...a: unknown[]) => unknown)(sql, ...rest); }) as typeof db.query;
}, 60_000);
afterAll(() => engine.disconnect());

test('scoped keyword reads on PGLite carry no broad-scope check and no second plan', async () => {
  for (const opts of scopes) {
    statements.length = 0;
    await engine.searchKeywordPages('zebra', opts, { limit: 10 });
    await engine.countKeywordPages('zebra', opts);
    const reads = statements.filter(sql => sql.includes('websearch_to_tsquery'));
    expect(reads).toHaveLength(2);
    for (const sql of reads) {
      expect(sql).not.toContain('generate_series');
      expect(sql).not.toContain('CASE WHEN (NOT EXISTS');
    }
  }
});

test('the page join alone returns the same pages, scores and counts', async () => {
  const scoped = <T>(read: (exec: ReturnType<typeof scopedRead>) => Promise<T>) => read(scopedRead((engine as unknown as { engineSql: SqlExecutor }).engineSql));
  for (const opts of scopes) for (const q of ['zebra', 'Zebra plan', '"zebra crossing"', 'crossing OR signoff', 'zebra -plan', 'Cobalt', 'nowhere']) {
    const read = async (dialect: KeywordPagesDialect) => [
      (await searchKeywordPages(scoped, q, opts, { limit: 10 }, dialect)).map(r => [r.slug, r.score, r.chunk_id, r.chunk_text]),
      await countKeywordPages(scoped, q, opts, dialect),
    ];
    expect(await read({ pageJoinOnly: true }), q).toEqual(await read({}));
  }
});
