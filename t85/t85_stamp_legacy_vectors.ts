// t_85e7b5f0: stamp #5553 embedding-input provenance on LEGACY vectors (embedded under v0.48, which records no
// input hash) so the v0.60 projection rebuild keeps them instead of nulling every vector. v0.48 embedded every page
// at contextual mode 'title' (pages.contextual_retrieval_mode = 'title' on all 50,960 pages) with the SAME
// buildContextualPrefix / wrapChunkForEmbedding as v0.60 (byte-identical functions), so the stamp is the hash the
// v0.60 writer would have recorded for that vector, given the page's current title.
// Only rows with a vector and NO provenance are touched. Run AFTER the schema migrations, BEFORE `projections drain`.
// usage: DATABASE_URL=... bun /work/t85_stamp_legacy_vectors.ts [--dry-run]
import postgres from '../app/node_modules/postgres/src/index.js';
import { PostgresEngine } from '../app/src/core/postgres-engine.ts';
import { embeddingWriteTarget, embeddingInputContext } from '../app/src/core/page-state/projections.ts';
import { embeddingInputHash, plainEmbeddingTier } from '../app/src/core/embedding-input-hash.ts';

const dry = process.argv.includes('--dry-run');
const url = process.env.DATABASE_URL!;
const engine = new PostgresEngine();
await engine.connect({ engine: 'postgres', database_url: url } as any);
const target = await embeddingWriteTarget(engine as any);
await engine.disconnect();
if (target.column.name !== 'embedding') throw new Error(`write column is ${target.column.name}, expected embedding`);
console.log(JSON.stringify({ column: target.column.name, dimensions: target.column.dimensions, provenanceModel: target.provenanceModel }));

const sql = postgres(url, { max: 4, onnotice: () => {} });
const pages = await sql<{ id: number; title: string; mode: string | null }[]>`
  SELECT id, title, contextual_retrieval_mode AS mode FROM pages`;
let stamped = 0, skippedMode = 0, pagesDone = 0;
const t0 = Date.now();
for (const p of pages) {
  const tier = plainEmbeddingTier(p.mode);
  if (p.mode === 'per_chunk_synopsis') { skippedMode++; continue; }   // synopsis vectors cannot be proven
  const rows = await sql<{ id: number; chunk_text: string; chunk_source: string | null }[]>`
    SELECT id, chunk_text, chunk_source FROM content_chunks
    WHERE page_id = ${p.id} AND embedding IS NOT NULL AND embedding_input_hash IS NULL`;
  if (rows.length) {
    const ctx = embeddingInputContext(target as any, p.title ?? '', null, rows);
    const ids = rows.map(r => r.id);
    const hashes = rows.map(r => embeddingInputHash(ctx, tier, r));
    if (!dry) await sql`
      UPDATE content_chunks c SET embedding_input_hash = u.h, embedded_text_hash = COALESCE(c.embedded_text_hash, md5(c.chunk_text))
      FROM (SELECT unnest(${sql.array(ids)}::int[]) AS id, unnest(${sql.array(hashes)}::text[]) AS h) u
      WHERE c.id = u.id AND c.embedding_input_hash IS NULL`;
    stamped += rows.length;
  }
  if (++pagesDone % 5000 === 0) console.log(`${pagesDone}/${pages.length} pages, ${stamped} chunks, ${Math.round((Date.now() - t0) / 1000)} s`);
}
console.log(JSON.stringify({ dry, pages: pages.length, stamped, skipped_synopsis_pages: skippedMode, seconds: Math.round((Date.now() - t0) / 1000) }));
await sql.end();
