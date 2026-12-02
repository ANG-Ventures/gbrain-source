-- t85/v2/12-input-tier.sql: what INPUT was each legacy vector built from: the raw chunk text, or the title prefix
-- plus the text ('title' tier)? No embed call: two chunks with the same text on pages with DIFFERENT titles get
-- cos ~1 when both inputs were the raw text, and clearly < 1 when both carried their own title prefix.
-- Pairs within one label, both pages in mode 'title', different titles, vector bytes differ (independent embeds).
\pset footer off
select 'page_modes', coalesce(contextual_retrieval_mode,'NULL'), count(*) from pages group by 2 order by 3 desc;
select 'chunk_label_by_mode', coalesce(p.contextual_retrieval_mode,'NULL'), c.model, coalesce(c.chunk_source,'NULL'), count(*)
  from content_chunks c join pages p on p.id=c.page_id where c.embedding is not null group by 2,3,4 order by 5 desc limit 30;
create temp table c as
  select c.id, c.page_id, c.model, md5(c.chunk_text) h, coalesce(c.chunk_source,'') s, c.embedding e,
         md5(coalesce(p.title,'')) th, p.contextual_retrieval_mode m
    from content_chunks c join pages p on p.id=c.page_id
   where c.embedding is not null and coalesce(c.chunk_source,'') <> 'fenced_code';
create index on c(h); analyze c;
create temp table tp as
  select distinct on (a.h, a.model, b.model) a.model ma, b.model mb, a.m mode_a, b.m mode_b, 1-(a.e <=> b.e) cos
    from c a join c b on b.h=a.h and b.page_id<>a.page_id and b.th<>a.th and a.e<>b.e and a.id<b.id
   where a.m = 'title' and b.m = 'title'
   order by a.h, a.model, b.model, a.id, b.id;
select 'diff_title_pairs', ma, mb, count(*), round(avg(cos)::numeric,5),
       round((percentile_cont(0.1) within group (order by cos))::numeric,5) p10,
       round((percentile_cont(0.5) within group (order by cos))::numeric,5) p50,
       round((percentile_cont(0.9) within group (order by cos))::numeric,5) p90,
       count(*) filter (where cos>=0.999) ge_0999, count(*) filter (where cos<0.99) lt_099
  from tp group by 2,3 order by 2,3;
