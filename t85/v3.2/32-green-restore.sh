#!/bin/bash
# t85/v3.1/32-green-restore.sh: RUNBOOK v3.1 step 5, restore the fenced snapshot as green, as the owner (gbrain, OID 10),
# without owners or ACLs. EXCLUDE_HNSW=1 is item 4 of t_bb653184: leave INDEX idx_chunks_embedding out of the restore
# list (pg_restore -l | grep -v | -L) so the HNSW build over the OLD vectors is skipped; the readback after 6c
# (30-green.sh 6c_hnsw_after_migrate) says whether apply-migrations rebuilds it anyway.
# Usage: 32-green-restore.sh [green=gbrain_v060] [dump=/var/lib/postgresql/data/blue-fenced.dump]
. "$(dirname "$0")/lib.sh"
G=${1:-gbrain_v060}; DUMPIN=${2:-/var/lib/postgresql/data/blue-fenced.dump}
L=$D/logs; mkdir -p "$L"
t0
qo postgres -c "drop database if exists $G" -c "create database $G"
LIST=""
if [ "${EXCLUDE_HNSW:-0}" = 1 ]; then
  DK exec "$PG" sh -c "pg_restore -l $DUMPIN > /tmp/restore.list && grep -v -E ' INDEX public idx_chunks_embedding ' /tmp/restore.list > /tmp/restore-nohnsw.list; wc -l < /tmp/restore.list; wc -l < /tmp/restore-nohnsw.list; grep -c ' INDEX public idx_chunks_embedding ' /tmp/restore.list" | paste -sd' ' | awk '{print "restore_list entries", $1, "-> without idx_chunks_embedding", $2, "(excluded", $3")"}'
  LIST="-L /tmp/restore-nohnsw.list"
fi
DK exec "$PG" sh -c "pg_restore -j4 -O -x -U gbrain -d $G $LIST $DUMPIN" >"$L/restore-green.log" 2>&1 || echo "pg_restore rc=$?"
t1 5_restore_green
echo "restore_errors $(grep -c '^pg_restore: error' "$L/restore-green.log" || true)"; { grep '^pg_restore: error' "$L/restore-green.log" || true; } | cut -c1-160 | head -5
qo "$G" -c "select 'green_restored', (select value from config where key='version'), (select count(*) from pages), (select count(embedding) from content_chunks), pg_get_userbyid((select datdba from pg_database where datname=current_database()))"
qo "$G" -c "select '5_hnsw_present', count(*) from pg_indexes where indexname='idx_chunks_embedding'"
qo "$G" -c "select '5_indexes', count(*), count(*) filter (where not indisvalid) invalid from pg_index i join pg_class c on c.oid=i.indrelid where c.relnamespace='public'::regnamespace"
