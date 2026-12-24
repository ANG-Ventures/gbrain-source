/**
 * On PGLite a keyword search whose words start no page title runs without the title-prefix arm: planning that arm's copy of
 * the page filters took longer than the search. Which pages the arm finds is keyword-title-prefix-and-as-isolation.test.ts.
 */
import { afterAll, beforeAll, expect, test } from 'bun:test';
import { scopedRead } from '../../src/core/engine-sql/brands.ts';
import type { SqlExecutor } from '../../src/core/engine-sql/executor.ts';
import { countKeywordPages, searchKeywordPages, type KeywordPagesDialect } from '../../src/core/engine-sql/keyword-pages.ts';
import { importFromContent } from '../../src/core/import-file.ts';
import { serializeMarkdown } from '../../src/core/markdown.ts';
import { PGLiteEngine } from '../../src/core/pglite-engine.ts';

let engine: PGLiteEngine;
const opts = { sourceId: 'default', excludePrivate: true, requireSafeChunks: true, titlePrefix: true };
const statements: string[] = [];
const titleArms = () => statements.filter(sql => sql.includes('p.title ILIKE') && sql.includes('JOIN sources'));

beforeAll(async () => {
  engine = new PGLiteEngine();
  await engine.connect({});
  await engine.initSchema();
  const seed = (slug: string, title: string, body: string) =>
    importFromContent(engine, slug, serializeMarkdown({}, body, '', { type: 'note', title, tags: [] }), { noEmbed: true });
  await seed('notes/title-only', 'Cobalt relay runbook', 'Stage four signoff.');
  await seed('notes/body-only', 'Weekly notes', 'The zebra crossing opened.');
  await seed('notes/both', 'Zebra plan', 'A zebra plan for the spring.');
  await engine.executeRaw(`INSERT INTO sources (id, name) VALUES ('other', 'other')`);
  await importFromContent(engine, 'notes/elsewhere', serializeMarkdown({}, 'Nothing here.', '', { type: 'note', title: 'Quartz ledger', tags: [] }), { noEmbed: true, sourceId: 'other' });
  const db = engine.db;
  const query = db.query.bind(db);
  db.query = ((sql: string, ...rest: unknown[]) => { statements.push(sql); return (query as (...a: unknown[]) => unknown)(sql, ...rest); }) as typeof db.query;
}, 60_000);
afterAll(() => engine.disconnect());

for (const [query, slugs, arms] of [['crossing', ['notes/body-only'], 0], ['Cobalt relay', ['notes/title-only'], 2]] as const) {
  test(`"${query}" runs the title arm in ${arms} of its 2 reads`, async () => {
    statements.length = 0;
    const rows = await engine.searchKeywordPages(query, opts, { limit: 10 });
    expect(await engine.countKeywordPages(query, opts)).toBe(slugs.length);
    expect(rows.map(r => r.slug)).toEqual([...slugs]);
    expect(titleArms()).toHaveLength(arms);
  });
}

test('a title only another source has is not returned or counted', async () => {
  statements.length = 0;
  expect(await engine.searchKeywordPages('Quartz', opts, { limit: 10 })).toEqual([]);
  expect(await engine.countKeywordPages('Quartz', opts)).toBe(0);
  expect(titleArms()).toHaveLength(2);
});

test('the probe changes no result', async () => {
  const scoped = <T>(read: (exec: ReturnType<typeof scopedRead>) => Promise<T>) => read(scopedRead((engine as unknown as { engineSql: SqlExecutor }).engineSql));
  for (const q of ['zebra', 'Zebra plan', '"Cobalt relay runbook"', 'crossing OR Cobalt', 'zebra -plan', 'signoff', 'ab', 'nowhere', '100% Cobalt_']) {
    const read = async (dialect: KeywordPagesDialect) => [
      (await searchKeywordPages(scoped, q, opts, { limit: 10 }, dialect)).map(r => [r.slug, r.score, r.chunk_id, r.chunk_text]),
      await countKeywordPages(scoped, q, opts, dialect),
    ];
    expect(await read({ titleProbe: true }), q).toEqual(await read({}));
  }
});

test('a session caps the GIN pending list, which every title lookup reads whole', async () => {
  expect(await engine.executeRaw<{ v: string }>(`SELECT current_setting('gin_pending_list_limit') AS v`)).toEqual([{ v: '128kB' }]);
});
