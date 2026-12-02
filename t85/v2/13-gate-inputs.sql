-- t85/v2/13-gate-inputs.sql: the facts the carry gate needs, on the pre-upgrade copy. Aggregates only.
\pset footer off
select 'text_hash', coalesce(model,'NULL'), count(*), count(*) filter (where embedded_text_hash is null) null_hash,
       count(*) filter (where embedded_text_hash is not null and embedded_text_hash<>md5(chunk_text)) wrong_hash,
       count(*) filter (where embedded_at is null) null_at
  from content_chunks where embedding is not null group by 2;
select 'deleted_pages', count(*) filter (where deleted_at is not null), count(*) from pages;
-- page updated after the vector was made: by how long (per chunk)
select 'page_updated_after_vector', b, count(*) from (
  select case when p.updated_at <= c.embedded_at then '0 not after'
              when p.updated_at <= c.embedded_at + interval '10 seconds' then '1 <=10s'
              when p.updated_at <= c.embedded_at + interval '10 minutes' then '2 <=10min'
              when p.updated_at <= c.embedded_at + interval '1 day' then '3 <=1d'
              else '4 >1d' end b
    from content_chunks c join pages p on p.id=c.page_id where c.embedding is not null) x group by b order by b;
-- the same, pages
select 'pages_updated_after_last_vector', count(*), count(*) filter (where p.updated_at > e.ts),
       count(*) filter (where p.updated_at > e.ts + interval '10 seconds')
  from pages p join (select page_id, max(embedded_at) ts from content_chunks where embedding is not null group by 1) e on e.page_id=p.id;
-- daily embed volume (spot the bulk runs)
select 'embed_day', embedded_at::date, model, count(*) from content_chunks where embedding is not null
 group by 2,3 having count(*) > 5000 order by 2;
-- calibration for the input-tier test: same text, different page, SAME title (identical input either way)
create temp table c as
  select c.id, c.page_id, c.model, md5(c.chunk_text) h, c.embedding e, md5(coalesce(p.title,'')) th
    from content_chunks c join pages p on p.id=c.page_id
   where c.embedding is not null and coalesce(c.chunk_source,'') <> 'fenced_code' and p.contextual_retrieval_mode='title';
create index on c(h); analyze c;
select 'same_title_pairs', count(*), round(avg(cos)::numeric,6),
       round((percentile_cont(0.1) within group (order by cos))::numeric,6) p10,
       round((percentile_cont(0.5) within group (order by cos))::numeric,6) p50,
       count(*) filter (where cos>=0.999), count(*) filter (where cos>=0.9999)
  from (select distinct on (a.h) 1-(a.e<=>b.e) cos from c a join c b on b.h=a.h and b.page_id<>a.page_id and b.th=a.th
        and a.e<>b.e and a.id<b.id order by a.h, a.id, b.id) s;
select 'diff_title_pairs_ge', count(*), count(*) filter (where cos>=0.9999), count(*) filter (where cos>=0.999)
  from (select distinct on (a.h) 1-(a.e<=>b.e) cos from c a join c b on b.h=a.h and b.page_id<>a.page_id and b.th<>a.th
        and a.e<>b.e and a.id<b.id order by a.h, a.id, b.id) s;
