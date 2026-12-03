-- t85/v3.1/41-stale-reconcile.sql: step 3, reconcile v0.60's `embed --stale --dry-run` count with the vectorless chunks.
-- v0.60's stale predicate (engine-sql/chunks.ts staleChunkWhere) skips pages with frontmatter embed_skip and large
-- pages held by page_embedding_budget, so those are counted apart here. Aggregates only.
\pset footer off
select 'vectorless_text_chunks', count(*),
       count(*) filter (where coalesce(p.frontmatter,'{}'::jsonb) ? 'embed_skip') embed_skip_pages,
       count(*) filter (where not (coalesce(p.frontmatter,'{}'::jsonb) ? 'embed_skip')
                          and exists (select 1 from page_embedding_budget b where b.page_id = p.id)) budget_held_pages,
       count(*) filter (where not (coalesce(p.frontmatter,'{}'::jsonb) ? 'embed_skip')
                          and not exists (select 1 from page_embedding_budget b where b.page_id = p.id)) would_embed_expected
  from content_chunks c join pages p on p.id = c.page_id
 where c.embedding is null and c.modality = 'text' and p.deleted_at is null;
-- carried rows on embed_skip / budget-held pages are not "fresh by mistake": they hold a pre-upgrade vector of the same row
select 'carried_on_skip_or_held_pages', count(*) from content_chunks c join pages p on p.id = c.page_id
 where c.embedding is not null and ((coalesce(p.frontmatter,'{}'::jsonb) ? 'embed_skip')
       or exists (select 1 from page_embedding_budget b where b.page_id = p.id));
-- page signatures (drift arm of the stale predicate): how many distinct values, and pages without one
select 'page_signatures', count(distinct embedding_signature), count(*) filter (where embedding_signature is null), count(*)
  from pages where deleted_at is null;
