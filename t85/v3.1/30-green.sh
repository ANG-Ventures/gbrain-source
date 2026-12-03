#!/bin/bash
# t85/v3.1/30-green.sh: RUNBOOK v3.1 step 6, build green (gbrain_v060) from the fenced snapshot, as the owner (OID 10,
# named gbrain throughout in v3.1). v0.60's OWN rebuild only: no label correction, no stamp, no carried vector.
#   a fence off on green   b 147 -> 145   c apply-migrations   d drop HNSW   e projections drain   f vector census
#   g stale dry-run (what the full re-embed will send)   [embed: 56-embed-full.sh, then 31-green-index.sh]
# Usage: 30-green.sh [green=gbrain_v060]
. "$(dirname "$0")/lib.sh"
G=${1:-gbrain_v060}
L=$D/logs/green-$G; mkdir -p "$L"
export AS=${AS:-gbrain}
TT=$(date +%s)
phase "6a fence off on green (green inherited blue's fence through the snapshot)"; t0
qo "$G" -c "select 'green_fence_off', t85_fence_off()" -c "select 'green_fence_status', * from t85_fence_status()"
t1 6a_fence_off
phase "6b version 147 -> 145"; t0
n=$(qo "$G" -c "update config set value='145' where key='version' and value='147' returning value" | grep -c '^145$' || true)
[ "$n" = 1 ] || { echo "version reset did not hit exactly one row (got $n)"; exit 1; }
t1 6b_version_reset
phase "6c apply-migrations (v0.60, as $AS)"; t0
app "$G" src/cli.ts apply-migrations --yes --mode off --no-autopilot-install >"$L/migrate.log" 2>&1
t1 6c_migrate
qo "$G" -c "select '6c_version_after', value from config where key='version'"
# item 4 of t_bb653184: was idx_chunks_embedding (re)built by apply-migrations? (schema replay has CREATE INDEX IF NOT EXISTS)
qo "$G" -c "select '6c_hnsw_after_migrate', count(*), coalesce(max(pg_size_pretty(pg_relation_size(indexrelid))),'-') from pg_index where indexrelid = to_regclass('public.idx_chunks_embedding')"
grep -n -i -E 'idx_chunks_embedding|hnsw' "$L/migrate.log" | cut -c1-200 | head -5 || true
grep -o 'pages_live_origin_key[^.]*' "$L/migrate.log" | head -2 || true
grep -c 'action_required' "$L/migrate.log" | sed 's/^/6c_action_required_lines /' || true
phase "6d drop the HNSW index (rebuilt once after the embed: every vector write below is non-HOT)"; t0
qo "$G" -c "drop index if exists idx_chunks_embedding"
qo "$G" -c "select '6d_hnsw_present', count(*) from pg_indexes where indexname='idx_chunks_embedding'"
t1 6d_drop_hnsw
phase "6e projections drain (v0.60's own rebuild)"; t0
app "$G" src/cli.ts projections drain --concurrency 8 >"$L/drain.log" 2>&1
t1 6e_drain
tail -3 "$L/drain.log" | sed -E 's/[[:cntrl:]]\[[0-9;]*m//g'
phase "6f vector census after the rebuild (ruling 1: no vector may survive; the embed writes every one)"; t0
qo "$G" -c "select '6f_chunks', count(*), count(embedding) with_vector, count(*) filter (where modality='text') text_chunks from content_chunks"
qo "$G" -c "select '6f_by_label', coalesce(model,'<null>'), count(*), count(embedding) from content_chunks group by 2 order by 3 desc limit 6"
qo "$G" -c "select '6f_pages', count(*) filter (where text_projection_revision is not distinct from knowledge_revision) sealed, count(*) total from pages where deleted_at is null"
qo "$G" -c "select '6f_queue', count(*) from page_projection_jobs"
t1 6f_census
phase "6g stale dry-run: what the full re-embed will embed"; t0
app "$G" src/cli.ts embed --stale --dry-run --json >"$L/stale-before.json" 2>"$L/stale-before.err" || echo "embed dry-run rc=$?"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("6g_stale_dry_run", {k:d.get(k) for k in ("would_embed","would_restamp","embedded","skipped","failures","total_chunks","pages_processed")})' "$L/stale-before.json" || head -c 600 "$L/stale-before.json"
qo "$G" -f /dev/stdin <"$(dirname "$0")/41-stale-reconcile.sql"
t1 6g_stale
printf '%s TIMING green_build_total %ss\n' "$(date -Is)" "$(( $(date +%s) - TT ))"
