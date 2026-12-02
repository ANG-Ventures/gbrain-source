-- t85/v2/11-provenance-exact.sql: step 1 follow-up. Is a cos~1 pair a COPY of one vector (bytes equal) or two
-- independent embeddings of the same input (bytes differ, cos still ~1)? Only the second proves the space.
\pset footer off
create temp table z as select id, page_id, coalesce(chunk_source,'') s, md5(chunk_text) h, embedding e, embedded_at t
  from content_chunks where model='zeroentropyai:zembed-1' and embedding is not null;
create temp table o as select id, page_id, coalesce(chunk_source,'') s, md5(chunk_text) h, embedding e, embedded_at t
  from content_chunks where model like 'openai:%' and embedding is not null;
create index on z(h); create index on o(h); analyze z; analyze o;
create temp table pairs as
  select distinct on (z.h) z.h, z.page_id=o.page_id same_page, z.e = o.e bytes_equal, 1 - (z.e <=> o.e) cos,
         o.t - z.t gap
    from z join o on o.h=z.h
   order by z.h, (z.page_id=o.page_id) desc, (z.e=o.e) asc, z.id, o.id;
select 'pairs_by_kind', same_page, bytes_equal, count(*), round(avg(cos)::numeric,5),
       round(min(cos)::numeric,4), round((percentile_cont(0.05) within group (order by cos))::numeric,5) p05,
       round((percentile_cont(0.5) within group (order by cos))::numeric,6) p50,
       count(*) filter (where cos>=0.99), count(*) filter (where cos>=0.95), min(gap), max(gap)
  from pairs group by 2,3 order by 2 desc,3;
-- independent (bytes differ) same-page pairs: the cleanest evidence (same page, same text, two separate embed calls
-- weeks apart, one labelled zembed, one labelled openai)
select 'independent_same_page_hist', width_bucket(cos, 0.9, 1.0000001, 10), count(*)
  from pairs where same_page and not bytes_equal group by 2 order by 2;
select 'independent_any_page_hist', width_bucket(cos, 0, 1.0000001, 20), count(*)
  from pairs where not bytes_equal group by 2 order by 2;
