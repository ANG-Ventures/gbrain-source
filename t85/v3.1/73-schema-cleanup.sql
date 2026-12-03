-- t85/v3.1/73-schema-cleanup.sql: step 4, the fork artifacts green does not carry. Run on green after the build, before
-- cutover. Every dropped object stays in blue (kept 7 days after cutover), in the pre-upgrade dump and in restic.
-- Nothing in v0.60 (src/), the deploy stack or hermes-home/hermes-agent reads any of them (rg, t85/v3/RESULT.md step 4).
\set ON_ERROR_STOP on
begin;
-- zembed: the function has no trigger attached (pg_trigger count 0 on the pre-upgrade copy); zembed was parked 2026-07-20
drop function if exists public.zembed_suppress_duplicate_terminal_onset();
-- hand-made 2026-07-25 backup tables (3,814 + 451 + 2,264 rows) and the fork's embedding_runs ledger (8 rows)
drop table if exists public.book_pages_backup_20260725_full, public.truncated_book_pages_backup_20260725,
                     public.embed_skip_backup_20260725, public.embedding_runs;
-- the fork's stage-timing column (fork migration 147): v0.60 never writes it; 20,231 historical values stay in blue
alter table public.mcp_request_log drop column if exists stage_timing;
commit;
