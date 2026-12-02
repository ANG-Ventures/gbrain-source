-- t85/v2/40-verify.sql: steps 2 and 3 proofs on green after the drain. Needs t85_blue (id, source_id, slug, th, src,
-- model, embedded_at, embedding) copied from the pre-upgrade DB (30-green.sh does it; dropped at the end). Aggregates only.
\pset footer off
-- V1: every vector on green is a pre-upgrade vector of the SAME row (no row got a vector it did not have)
select 'V1_vectors', count(*) total, count(*) filter (where b.id is null) not_in_blue
  from content_chunks c left join t85_blue b on b.id = c.id where c.embedding is not null;
-- V2: ...and that row is the same chunk identity (source, slug, text, chunk_source) with the identical vector bytes
select 'V2_identity', count(*) compared,
       count(*) filter (where (p.source_id, p.slug) is distinct from (b.source_id, b.slug)) page_changed,
       count(*) filter (where md5(c.chunk_text) <> b.th) text_changed,
       count(*) filter (where coalesce(c.chunk_source,'') <> b.src) source_changed,
       count(*) filter (where c.embedding <> b.embedding) vector_changed
  from content_chunks c join t85_blue b on b.id = c.id join pages p on p.id = c.page_id where c.embedding is not null;
-- V2b: the 1,077 duplicate (page, text, source) groups of the old store: every kept member still holds its own vector
with d as (select b.id from t85_blue b join (select source_id, slug, th, src from t85_blue where embedding is not null
             group by 1,2,3,4 having count(*) > 1) g using (source_id, slug, th, src))
select 'V2b_duplicate_members', count(*) old_members, count(c.embedding) kept_with_vector,
       count(*) filter (where c.embedding is not null and c.embedding <> b.embedding) kept_with_other_vector
  from d join t85_blue b using (id) left join content_chunks c on c.id = d.id;
-- V3: what is left for re-embedding, and why
select 'V3_left', count(*) chunks, sum(length(c.chunk_text)) chars,
       count(*) filter (where b.id is null) new_rows_from_rechunk,
       count(*) filter (where b.id is not null and md5(c.chunk_text) <> b.th) text_changed_same_row,
       count(*) filter (where b.id is not null and md5(c.chunk_text) = b.th) same_text_vector_dropped
  from content_chunks c left join t85_blue b on b.id = c.id
 where c.embedding is null and c.modality = 'text';
-- V3b: same text kept-row vectors dropped, by the stamp gate reason recorded in blue terms
select 'V3b_dropped_same_text', case when pg.updated_at > b.embedded_at then 'G3_page_updated_after_vector' else 'other' end, count(*)
  from content_chunks c join t85_blue b on b.id = c.id join pages pg on pg.id = c.page_id
 where c.embedding is null and md5(c.chunk_text) = b.th and b.embedding is not null group by 2 order by 2;
-- V4: labels and provenance on what is kept
select 'V4_kept', c.model, count(*), count(c.embedding_input_hash) recorded, count(*) filter (where c.embedded_text_hash = md5(c.chunk_text)) text_ok
  from content_chunks c where c.embedding is not null group by 2;
select 'V4_pages', count(*) filter (where text_projection_revision is not distinct from knowledge_revision) sealed, count(*) total
  from pages where deleted_at is null;
select 'V4_queue', count(*) from page_projection_jobs;
