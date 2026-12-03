#!/bin/bash
# t85/v3.1/00-pg-up-restore.sh: start the isolated pg16 rehearsal cluster and restore the pre-upgrade dump as `gbrain`
# (the live DB name, so blue in the rehearsal has the live name). The restored `gbrain` is never written after this.
# v3: the cluster runs with the LIVE settings (pg_settings read 2026-12-02: shared_buffers 6 GB, maintenance_work_mem
# 1 GB, max_parallel_maintenance_workers 2, max_worker_processes 8, max_parallel_workers 8, max_wal_size 8 GB,
# work_mem 32 MB). The blue stand-in restore runs uncapped; 01-cap.sh then caps the container to the live limits
# (docker inspect gbrain-pg: 2 CPUs, 14 GiB, shm 8 GiB) before the window starts, so every window timing is live-shaped.
# Usage: 00-pg-up-restore.sh [db=gbrain]
. "$(dirname "$0")/lib.sh"
db=${1:-gbrain}
mkdir -p "$D/pgdata" "$D/gh" "$D/logs"
if ! DK inspect "$PG" >/dev/null 2>&1; then
  phase pg_up
  # --network none: the cluster cannot reach anything. trust auth is safe for the same reason.
  DK run -d --name "$PG" --network none --shm-size=8g \
    -e POSTGRES_USER=gbrain -e POSTGRES_DB=postgres -e POSTGRES_HOST_AUTH_METHOD=trust \
    -v "$D/pgdata":/var/lib/postgresql/data -v "$(dirname "$DUMP")":/dump:ro "$PGIMG" \
    -c shared_buffers=6GB -c work_mem=32MB -c maintenance_work_mem=1GB -c max_wal_size=8GB \
    -c max_parallel_maintenance_workers=2 -c max_worker_processes=8 -c max_parallel_workers=8 \
    -c shared_preload_libraries=pg_stat_statements >/dev/null
  for _ in $(seq 60); do DK exec "$PG" pg_isready -q -U gbrain -d postgres && break; sleep 2; done
fi
phase restore "$db"
q postgres -c "create database $db"
t0
DK exec "$PG" pg_restore -j8 -U gbrain -d "$db" --no-owner --role=gbrain /dump/"$(basename "$DUMP")" >"$D/logs/restore-$db.log" 2>&1 || {
  echo "pg_restore rc=$? (errors below; a nonzero rc with only extension-comment errors is tolerated, judged below)"; }
t1 "restore_$db"
grep -c '^pg_restore: error' "$D/logs/restore-$db.log" || true
{ grep '^pg_restore: error' "$D/logs/restore-$db.log" || true; } | sed -E 's/(VALUES|values) .*/\1 <elided>/' | head -20
q "$db" -c "select 'restored', (select value from config where key='version'), (select count(*) from pages), (select count(*) from content_chunks), (select count(embedding) from content_chunks), pg_size_pretty(pg_database_size('$db'))"
