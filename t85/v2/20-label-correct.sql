-- t85/v2/20-label-correct.sql: step 1's conclusion applied on green (after the schema migrations, before the stamp).
-- The 959,867 vectors labelled zeroentropyai:zembed-1 were produced by OpenAI text-embedding-3-large and mislabelled by
-- upstream bug #2846 (upsertChunks fell back to the compiled DEFAULT_EMBEDDING_MODEL = 'zeroentropyai:zembed-1' when the
-- embed path passed no model; live ran v0.42.57 with that fallback until the v0.48.2 parity upgrade, 2026-09-04).
-- Evidence: t85/v2/RESULT.md step 1 (3,661 independently embedded same-text pairs across the two labels: median
-- cosine 0.99996). The row's vector, text, timestamps are untouched; only the label is corrected and the text hash the
-- v0.42 writer never recorded is filled from the row's own text (the text that vector was built from, see 21-stamp.ts G2).
-- The audit note goes into `config` (a row, not a schema object, so the schema stays fresh-install equal).
\set ON_ERROR_STOP on
begin;
create temp table t85_fix on commit drop as
  select id from content_chunks
   where model = 'zeroentropyai:zembed-1' and embedding is not null and vector_dims(embedding) = 1536
     and embedded_text_hash is null and embedding_input_hash is null;
select 'label_fix_rows', count(*) from t85_fix;
update content_chunks c set model = 'openai:text-embedding-3-large', embedded_text_hash = md5(c.chunk_text)
  from t85_fix f where c.id = f.id;
insert into config(key, value) values ('audit.t85_embedding_label_correction', json_build_object(
  'at', now(), 'card', 't_f628f63e', 'rows', (select count(*) from t85_fix),
  'from', 'zeroentropyai:zembed-1', 'to', 'openai:text-embedding-3-large',
  'also', 'embedded_text_hash := md5(chunk_text) on the same rows (v0.42 recorded none)',
  'why', 'upstream #2846 mislabel (compiled default fallback); same-space proof in gbrain-source t85/v2/RESULT.md step 1',
  'embedded_at', 'unchanged')::text)
  on conflict (key) do update set value = excluded.value;
select 'labels_after', model, count(*), count(embedded_text_hash) from content_chunks where embedding is not null group by 2 order by 2;
commit;
