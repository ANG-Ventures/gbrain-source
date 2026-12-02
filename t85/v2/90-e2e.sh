#!/bin/bash
# t85/v2/90-e2e.sh: step 7, ONE clean end-to-end rehearsal of runbook v2 on a FRESH cluster, in runbook order, timed.
# The original pre-upgrade dump stands in for live blue. Every step prints a readback line. No key, no network.
. "$(dirname "$0")/lib.sh"
V2=$(dirname "$0")
E=$D/e2e; mkdir -p "$E"
TT=$(date +%s)
step() { printf '\n%s ===== %s\n' "$(date -Is)" "$*"; }
step "R0 fresh cluster + restore the pre-upgrade dump as blue (stand-in for live gbrain)"
bash "$V2/00-pg-up-restore.sh" gbrain
step "R2 fence blue (content writes refused, reads + operational writes allowed)"; t0
q gbrain -f /dev/stdin <"$V2/50-fence.sql" >/dev/null
q gbrain -c "select 'fenced_tables', t85_fence_on('t_f628f63e')" -c "select 'fence_status', * from t85_fence_status()"
e=$(q gbrain -c "update pages set title=title where id=(select min(id) from pages)" 2>&1 || true)
echo "probe_content_write: $(printf '%s' "$e" | grep -o 'gbrain maintenance fence[^,]*' | head -1)"
t1 fence_blue
step "R3 authoritative snapshot of fenced blue (pg_dump -Fc)"; t0
DK exec "$PG" sh -c "pg_dump -Fc -Z1 -U gbrain -d gbrain -f /var/lib/postgresql/data/blue-fenced.dump"
DK exec "$PG" sh -c "ls -l /var/lib/postgresql/data/blue-fenced.dump" | awk '{print "snapshot_bytes", $5}'
q gbrain -c "select 'snapshot_lsn', pg_current_wal_lsn()"
t1 snapshot
step "R4 restore the snapshot as green (gbrain_v060)"; t0
q postgres -c "drop database if exists gbrain_v060" -c "create database gbrain_v060"
DK exec "$PG" pg_restore -j8 -U gbrain -d gbrain_v060 --no-owner --role=gbrain /var/lib/postgresql/data/blue-fenced.dump >"$E/restore-green.log" 2>&1 || echo "pg_restore rc=$?"
echo "restore_errors $(grep -c '^pg_restore: error' "$E/restore-green.log" || true)"
q gbrain_v060 -c "select 'green_restored', (select value from config where key='version'), (select count(*) from pages), (select count(embedding) from content_chunks)"
t1 restore_green
step "R5-R9 build green: fence off on green, 147->145, migrate, label fix, stamp, drain, HNSW, analyze, verify, stale check"
SKIP_CLONE=1 bash "$V2/30-green.sh" gbrain_v060 gbrain
step "R10 schema: drop fork artifacts, fresh-install compare"; t0
bash "$V2/70-fresh.sh"
bash "$V2/72-schema.sh" gbrain_v060 | grep -E '^(object_keys|summary|only_|changed_real|equal_)'
t1 schema
step "R11-R14 cutover (rename) with green fenced, acceptance, rollback drill H, cutover again, lift, rollback drill L"
bash "$V2/80-cutover-drill.sh" 2>&1 | grep -v -e '^NOTICE' -e '^Error' -e '^Fix:' -e '^Request:'
step "R15 final cutover state + remove the fence functions from green"
q postgres -c "alter database gbrain_v060 with allow_connections true" >/dev/null
bash -c ". $V2/lib.sh; q postgres -c \"alter database gbrain with allow_connections false\" -c \"alter database gbrain_v060 with allow_connections false\" -c \"select count(pg_terminate_backend(pid)) from pg_stat_activity where datname in ('gbrain','gbrain_v060') and pid<>pg_backend_pid()\" >/dev/null; q postgres -c begin -c \"alter database gbrain rename to gbrain_v048\" -c \"alter database gbrain_v060 rename to gbrain\" -c commit >/dev/null; q postgres -c \"alter database gbrain with allow_connections true\" >/dev/null"
q gbrain -c "select 'serving_version', value from config where key='version'"
q gbrain -f /dev/stdin <"$V2/74-fence-drop.sql"
DK exec "$PG" pg_dump -s -O -x -U gbrain -d gbrain >"$D/logs/schema/final.schema.sql"
python3 "$V2/71-schema-compare.py" "$D/logs/schema/fresh.schema.sql" "$D/logs/schema/final.schema.sql" | grep -E '^(object_keys|summary|only_|changed_real|equal_)'
printf '%s TIMING e2e_total %ss\n' "$(date -Is)" "$(( $(date +%s) - TT ))"
