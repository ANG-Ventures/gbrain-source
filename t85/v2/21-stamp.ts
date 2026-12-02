// t85/v2/21-stamp.ts: step 3. Record #5553 embedding-input provenance on LEGACY vectors with v0.60's OWN writer
// (embeddingWriteTarget + embeddingInputContext + embeddingInputHash, the functions stampEmbeddingInputs and the
// projection keep plan use), through v0.60's own engine connection (no separate driver import: round 2's stamp died
// importing ../app/node_modules/postgres, which v0.60 vendors).
// Run on green AFTER the schema migrations and the label correction (20-label-correct.sql), BEFORE `projections drain`,
// so that v0.60's projection rebuild itself decides which row keeps which vector (one row, one vector, same page).
// Fail-closed gate (a row that misses any rule stays unrecorded; the rebuild then nulls it and it is re-embedded):
//   G1 the row holds a 1536-wide vector in `embedding`, labelled the write target's provenance model
//   G2 embedded_text_hash = md5(chunk_text)  (the text the vector was built from; v0.42/v0.48 never kept a vector
//      across a text change at a row: ON CONFLICT ... WHEN EXCLUDED.chunk_text != chunk_text THEN EXCLUDED.embedding)
//   G3 the page is live (deleted_at IS NULL) and was NOT updated after the vector was made (pages.updated_at <=
//      embedded_at), so the title the prefix was built from is the current title (a title change, a rename, the
//      2026-09-05 title-precedence reconcile all set updated_at = now())
//   G4 text modality, page mode 'title' or NULL/'none' (never per_chunk_synopsis: a synopsis cannot be recomputed)
// usage (via lib.sh app): bun /v2/21-stamp.ts [--dry-run]
import { PostgresEngine } from '/app/src/core/postgres-engine.ts';
import { embeddingWriteTarget, embeddingInputContext } from '/app/src/core/page-state/projections.ts';
import { embeddingInputHash, plainEmbeddingTier } from '/app/src/core/embedding-input-hash.ts';

const dry = process.argv.includes('--dry-run');
const engine = new PostgresEngine();
await engine.connect({ engine: 'postgres', database_url: process.env.DATABASE_URL! } as any);
const raw = <T>(s: string, p: unknown[] = []) => engine.executeRaw<T>(s, p);
const target = await embeddingWriteTarget(engine as any);
if (target.column.name !== 'embedding' || target.column.dimensions !== 1536 || !target.provenanceModel)
  throw new Error(`unexpected write target ${JSON.stringify({ c: target.column, m: target.provenanceModel })}`);
console.log(JSON.stringify({ column: target.column.name, dimensions: target.column.dimensions, provenanceModel: target.provenanceModel }));

const gate = `c.embedding IS NOT NULL AND vector_dims(c.embedding) = 1536 AND c.model = $1
  AND c.embedded_text_hash = md5(c.chunk_text) AND c.embedding_input_hash IS NULL AND c.modality = 'text'
  AND p.deleted_at IS NULL AND p.updated_at <= c.embedded_at
  AND (p.contextual_retrieval_mode IS NULL OR p.contextual_retrieval_mode IN ('title','none'))`;
// census of every legacy row by the first rule it fails (counts only)
const census = await raw<{ reason: string; n: number }>(`SELECT CASE
    WHEN c.embedding IS NULL THEN 'no_vector'
    WHEN c.embedding_input_hash IS NOT NULL THEN 'already_recorded'
    WHEN vector_dims(c.embedding) <> 1536 THEN 'G1_dims'
    WHEN c.model IS DISTINCT FROM $1 THEN 'G1_label'
    WHEN c.embedded_text_hash IS DISTINCT FROM md5(c.chunk_text) THEN 'G2_text_hash'
    WHEN p.deleted_at IS NOT NULL THEN 'G3_deleted_page'
    WHEN p.updated_at > c.embedded_at THEN 'G3_page_updated_after_vector'
    WHEN c.modality <> 'text' THEN 'G4_modality'
    WHEN p.contextual_retrieval_mode NOT IN ('title','none') THEN 'G4_mode'
    ELSE 'stamp' END AS reason, count(*)::int AS n
  FROM content_chunks c JOIN pages p ON p.id = c.page_id GROUP BY 1 ORDER BY 1`, [target.provenanceModel]);
console.log(JSON.stringify({ census }));

const pages = await raw<{ id: number }>(`SELECT DISTINCT c.page_id AS id FROM content_chunks c JOIN pages p ON p.id=c.page_id
  WHERE ${gate} ORDER BY 1`, [target.provenanceModel]);
let stamped = 0;
const t0 = Date.now();
const BATCH = 400;
for (let i = 0; i < pages.length; i += BATCH) {
  const ids = pages.slice(i, i + BATCH).map(p => Number(p.id));
  const meta = await raw<{ id: number; title: string | null; mode: string | null; gen: string | null }>(
    `SELECT id, title, contextual_retrieval_mode AS mode, corpus_generation::text AS gen FROM pages WHERE id = ANY($1::int[])`, [ids]);
  // ALL chunks of the page feed the context (bodyHash is the synopsis document; unused by the title tier, kept exact)
  const all = await raw<{ id: number; page_id: number; chunk_text: string; chunk_source: string | null; chunk_index: number; ok: boolean }>(
    `SELECT c.id, c.page_id, c.chunk_text, c.chunk_source, c.chunk_index, (${gate}) AS ok
       FROM content_chunks c JOIN pages p ON p.id = c.page_id WHERE c.page_id = ANY($2::int[]) ORDER BY c.page_id, c.chunk_index`,
    [target.provenanceModel, ids]);
  const byPage = new Map<number, typeof all>();
  for (const r of all) byPage.set(Number(r.page_id), [...(byPage.get(Number(r.page_id)) ?? []), r]);
  const upId: number[] = [], upHash: string[] = [];
  for (const p of meta) {
    const chunks = byPage.get(Number(p.id)) ?? [];
    const ctx = embeddingInputContext(target as any, p.title ?? '', p.gen, chunks);
    const tier = plainEmbeddingTier(p.mode);
    for (const c of chunks) if (c.ok) { upId.push(Number(c.id)); upHash.push(embeddingInputHash(ctx, tier, c)); }
  }
  if (!dry && upId.length) await raw(`UPDATE content_chunks c SET embedding_input_hash = u.h
      FROM (SELECT unnest($1::int[]) AS id, unnest($2::text[]) AS h) u WHERE c.id = u.id AND c.embedding_input_hash IS NULL`, [upId, upHash]);
  stamped += upId.length;
  if ((i / BATCH) % 25 === 0) console.log(`${Math.min(i + BATCH, pages.length)}/${pages.length} pages, ${stamped} rows, ${Math.round((Date.now() - t0) / 1000)} s`);
}
console.log(JSON.stringify({ dry, pages: pages.length, stamped, seconds: Math.round((Date.now() - t0) / 1000) }));
await engine.disconnect();
