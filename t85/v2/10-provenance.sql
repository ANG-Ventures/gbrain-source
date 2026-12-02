-- t85/v2/10-provenance.sql: step 1, vector provenance, on the restored PRE-UPGRADE copy (db gbrain). Aggregates only:
-- no row text leaves the cluster. Read-only (temp tables only).
\pset footer off
-- 1a. labels, dims, embedded_at range
select 'label', coalesce(model,'NULL'), count(*), count(embedding), min(vector_dims(embedding)), max(vector_dims(embedding)),
       min(embedded_at)::date, max(embedded_at)::date
  from content_chunks group by model order by 3 desc;
-- 1b. per-month label mix (when the label flipped)
select 'label_month', to_char(date_trunc('month', embedded_at),'YYYY-MM'), coalesce(model,'NULL'), count(*)
  from content_chunks where embedding is not null group by 2,3 order by 2,3;
-- 1c. the first and last day each label was written (by embedded_at day), to line up with deploys
select 'label_days', coalesce(model,'NULL'), count(distinct embedded_at::date), min(embedded_at), max(embedded_at)
  from content_chunks where embedding is not null group by 2 order by 2;
-- the store's own config
select 'config', key, value from config where key in ('embedding_model','embedding_dimensions','version','embedding_signature') order by key;

-- 1d. identical text under BOTH labels. Same space => cosine ~1 for the same input; different models => unrelated.
create temp table z as select id, page_id, coalesce(chunk_source,'') s, md5(chunk_text) h, embedding e
  from content_chunks where model='zeroentropyai:zembed-1' and embedding is not null;
create temp table o as select id, page_id, coalesce(chunk_source,'') s, md5(chunk_text) h, embedding e
  from content_chunks where model like 'openai:%' and embedding is not null;
create index on z(h); create index on o(h);
analyze z; analyze o;
-- one pair per text hash; prefer the same page and source (same embed input up to the title prefix)
create temp table pairs as
  select distinct on (z.h) z.h, (z.page_id=o.page_id and z.s=o.s) same_identity, 1 - (z.e <=> o.e) cos
    from z join o on o.h=z.h
   order by z.h, (z.page_id=o.page_id and z.s=o.s) desc, z.id, o.id;
select 'pairs', same_identity, count(*), round(avg(cos)::numeric,4), round(min(cos)::numeric,4),
       round((percentile_cont(0.01) within group (order by cos))::numeric,4) p01,
       round((percentile_cont(0.5) within group (order by cos))::numeric,4) p50,
       count(*) filter (where cos>=0.999) ge_0999, count(*) filter (where cos>=0.99) ge_099,
       count(*) filter (where cos>=0.9) ge_09, count(*) filter (where cos<0.5) lt_05
  from pairs group by same_identity order by 2 desc;
-- histogram of all pairs
select 'pairs_hist', width_bucket(cos, 0, 1.0000001, 10) b, count(*) from pairs group by 2 order by 2;
-- 1e. control, different text, SAME label (what an unrelated pair looks like in this space): 20k random pairs
select 'control_random_pairs_same_label_openai', round(avg(1-(a.e <=> b.e))::numeric,4)
  from (select e, row_number() over (order by md5(id::text)) r from o limit 20000) a
  join (select e, row_number() over (order by md5((id*7)::text)) r from o limit 20000) b using (r);
select 'control_random_pairs_cross_label', round(avg(1-(a.e <=> b.e))::numeric,4)
  from (select e, row_number() over (order by md5(id::text)) r from z limit 20000) a
  join (select e, row_number() over (order by md5((id*7)::text)) r from o limit 20000) b using (r);
-- 1f. mean vector of each label (a different model's space has a different mean direction); cosine between means
select 'mean_vector_cosine', round((1 - ((select avg(e) from z) <=> (select avg(e) from o)))::numeric,4);
