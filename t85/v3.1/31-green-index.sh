#!/bin/bash
# t85/v3.1/31-green-index.sh: RUNBOOK v3 step 8, after the full embed: build the HNSW index once, vacuum analyze, and read
# back index validity and planner statistics (the outside read: readbacks after each build step).
# Usage: 31-green-index.sh [green=gbrain_v060]
. "$(dirname "$0")/lib.sh"
G=${1:-gbrain_v060}
phase "8a HNSW build (maintenance_work_mem 7GB, 2 parallel workers: the live settings for this one statement)"; t0
qo "$G" -c "set maintenance_work_mem='7GB'" -c "set max_parallel_maintenance_workers=2" \
  -c "create index idx_chunks_embedding on content_chunks using hnsw (embedding vector_cosine_ops)"
t1 8a_hnsw
qo "$G" -c "select '8a_index', i.indexrelid::regclass, i.indisvalid, i.indisready, pg_size_pretty(pg_relation_size(i.indexrelid)) from pg_index i where i.indexrelid = 'idx_chunks_embedding'::regclass"
phase "8b vacuum analyze"; t0
qo "$G" -c "vacuum analyze content_chunks" -c "vacuum analyze pages"
t1 8b_analyze
qo "$G" -c "select '8b_stats', relname, n_live_tup, n_dead_tup, last_vacuum is not null or last_autovacuum is not null vacuumed, last_analyze is not null or last_autoanalyze is not null analyzed from pg_stat_user_tables where relname in ('content_chunks','pages') order by 2"
qo "$G" -c "select '8b_invalid_indexes', count(*) from pg_index where not indisvalid"
