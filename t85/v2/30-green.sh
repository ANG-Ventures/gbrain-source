#!/bin/bash
# t85/v2/30-green.sh: build green (gbrain_v060) from the pre-upgrade copy and prove steps 1-3 on it.
# Rehearsal form: green = CREATE DATABASE ... TEMPLATE gbrain (the restored pre-upgrade copy, never written).
# On live, green comes from the fenced dump instead (RUNBOOK.md step 4); every step after the copy is identical.
# Usage: 30-green.sh [green=gbrain_v060] [blue=gbrain]
. "$(dirname "$0")/lib.sh"
G=${1:-gbrain_v060}; B=${2:-gbrain}
L=$D/logs/green-$G; mkdir -p "$L"
TT=$(date +%s)
if [ "${SKIP_CLONE:-0}" != 1 ]; then
  phase clone; t0
  q postgres -c "drop database if exists $G" -c "create database $G template $B"
  t1 clone
fi
# green inherits blue's write fence through the copy: lift it on green only (the build writes every content table)
if [ -n "$(q "$G" -c "select 1 from pg_proc where proname='t85_fence_off'")" ]; then
  q "$G" -c "select 'green_fence_off', t85_fence_off()"
fi
phase version_reset; t0
# the fork's own v146/v147 occupy upstream's numbers: reset to 145 so upstream 146/147 run (RESULT.md 3a of round 2)
n=$(q "$G" -c "update config set value='145' where key='version' and value='147' returning value" | grep -c '^145$' || true)
[ "$n" = 1 ] || { echo "version reset did not hit exactly one row (got $n)"; exit 1; }
t1 version_reset
phase migrate; t0
app "$G" src/cli.ts apply-migrations --yes --mode off --no-autopilot-install >"$L/migrate.log" 2>&1
t1 migrate
q "$G" -c "select 'version_after', value from config where key='version'"
phase drop_hnsw; t0
# every row update below is non-HOT and would insert into the HNSW graph (~2,300 rows/min, round 2): build it once, after
q "$G" -c "drop index if exists idx_chunks_embedding"
t1 drop_hnsw
phase label_correct; t0
q "$G" -f /dev/stdin <"$(dirname "$0")/20-label-correct.sql" | tee "$L/label.out"
t1 label_correct
phase stamp; t0
app "$G" /v2/21-stamp.ts >"$L/stamp.log" 2>&1
t1 stamp
grep -E '^\{' "$L/stamp.log"
phase drain; t0
app "$G" src/cli.ts projections drain --concurrency 8 >"$L/drain.log" 2>&1
t1 drain
tail -5 "$L/drain.log" | sed -E 's/[[:cntrl:]]\[[0-9;]*m//g'
phase hnsw; t0
q "$G" -c "set maintenance_work_mem='7GB'" -c "set max_parallel_maintenance_workers=8" \
  -c "create index idx_chunks_embedding on content_chunks using hnsw (embedding vector_cosine_ops)"
t1 hnsw
phase analyze; t0
q "$G" -c "vacuum analyze content_chunks" -c "vacuum analyze pages"
t1 analyze
phase verify; t0
q "$G" -c "drop table if exists t85_blue" -c "create unlogged table t85_blue(id int primary key, source_id text, slug text, th text, src text, model text, embedded_at timestamptz, embedding vector(1536))"
q "$B" -c "copy (select c.id, p.source_id, p.slug, md5(c.chunk_text), coalesce(c.chunk_source,''), c.model, c.embedded_at, c.embedding from content_chunks c join pages p on p.id=c.page_id) to stdout (format binary)" \
  | q "$G" -c "copy t85_blue from stdin (format binary)"
q "$G" -c "create index on t85_blue(source_id, slug, th, src)"
q "$G" -f /dev/stdin <"$(dirname "$0")/40-verify.sql" | tee "$L/verify.out"
q "$G" -c "drop table t85_blue"
t1 verify
phase stale_check; t0
app "$G" src/cli.ts embed --stale --dry-run --json >"$L/stale.json" 2>"$L/stale.err" || echo "embed dry-run rc=$?"
t1 stale_check
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("stale_dry_run", {k:d.get(k) for k in ("would_embed","would_restamp","embedded","skipped","failures","total_chunks")})' "$L/stale.json" || head -c 600 "$L/stale.json"
q "$G" -c "select 'null_vector_text_chunks', count(*) from content_chunks c join pages p on p.id=c.page_id where c.embedding is null and c.modality='text' and p.deleted_at is null"
printf '%s TIMING green_total %ss\n' "$(date -Is)" "$(( $(date +%s) - TT ))"
