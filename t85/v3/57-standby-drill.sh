#!/bin/bash
# t85/v3/57-standby-drill.sh: ruling 4's post-cutover standby readback, drilled on a REAL physical pg16 standby (same image
# as live) of a small primary: the cutover rename (80-rename.sh, unchanged), then the exact readback the runbook asks
# for: the standby is still in recovery, has replayed past RENAME_LSN, and reads the same database OIDs as the primary.
# Small databases on purpose: the mechanics are the catalog rename and WAL replay, not data volume. Self-contained:
# two containers in one network namespace (primary :5432, standby :5433), removed at the end.
. "$(dirname "$0")/lib.sh"
P=$CARD-sb-primary; S=$CARD-sb-standby; R=$D/sb; mkdir -p "$R"
DK rm -f "$S" "$P" >/dev/null 2>&1 || true
DK run --rm -v "$R":/r --entrypoint rm "$PGIMG" -rf /r/pdata /r/sdata; mkdir -p "$R/pdata" "$R/sdata"; chmod 777 "$R/sdata"
DK run -d --name "$P" --network none -e POSTGRES_USER=gbrain -e POSTGRES_DB=postgres -e POSTGRES_HOST_AUTH_METHOD=trust \
  -v "$R/pdata":/var/lib/postgresql/data "$PGIMG" -c wal_level=replica >/dev/null
for _ in $(seq 60); do DK exec "$P" pg_isready -q -h 127.0.0.1 -U gbrain -d postgres && break; sleep 1; done
sp() { DK exec -i "$P" psql -X -At -v ON_ERROR_STOP=1 -U gbrain "$@"; }
ss() { DK exec -i "$S" psql -X -At -v ON_ERROR_STOP=1 -U gbrain -p 5433 "$@"; }
sp -d postgres -c "create database gbrain" -c "create database gbrain_v060" >/dev/null
sp -d gbrain -c "create table config(key text primary key, value text)" -c "insert into config values ('version','147')" >/dev/null
sp -d gbrain_v060 -c "create table config(key text primary key, value text)" -c "insert into config values ('version','344')" >/dev/null
# the standby: pg_basebackup with a physical slot, then postgres on :5433 in the primary's namespace
DK run -d --name "$S" --network "container:$P" -u postgres -v "$R/sdata":/var/lib/postgresql/data --entrypoint sh "$PGIMG" -c \
  'pg_basebackup --checkpoint=fast -h 127.0.0.1 -p 5432 -U gbrain -D /var/lib/postgresql/data/s -X stream -R -C -S gbrain_standby_drill && chmod 700 /var/lib/postgresql/data/s && exec postgres -D /var/lib/postgresql/data/s -p 5433' >/dev/null
for _ in $(seq 90); do DK exec "$S" pg_isready -q -h 127.0.0.1 -p 5433 -U gbrain -d postgres 2>/dev/null && break; sleep 1; done
DK exec "$S" pg_isready -q -h 127.0.0.1 -p 5433 -U gbrain -d postgres || { echo "standby did not start:"; DK logs "$S" 2>&1 | tail -8; exit 1; }
echo "standby_in_recovery $(ss -d postgres -c 'select pg_is_in_recovery()')"
echo "primary_sees $(sp -d postgres -c "select application_name||' '||state from pg_stat_replication")"
# the cutover, with the runbook's own script (OWNER=gbrain: the drill primary has no window role)
PG=$P OWNER=gbrain bash "$(dirname "$0")/80-rename.sh" gbrain_v060 gbrain_v048 | tee "$R/rename.out"
LSN=$(awk -F'|' '/^RENAME_LSN/{print $2}' "$R/rename.out")
# the runbook readback on the standby (RUNBOOK step 14): replayed past RENAME_LSN, same OIDs, still a standby
for _ in $(seq 30); do [ "$(ss -d postgres -c "select pg_last_wal_replay_lsn() >= '$LSN'::pg_lsn")" = t ] && break; sleep 1; done
echo "standby_replay_past_rename $(ss -d postgres -c "select pg_last_wal_replay_lsn() >= '$LSN'::pg_lsn, pg_last_wal_replay_lsn(), '$LSN'")"
PO=$(sp -d postgres -c "select string_agg(datname||'='||oid, ',' order by datname) from pg_database where datname like 'gbrain%'")
SO=$(ss -d postgres -c "select string_agg(datname||'='||oid, ',' order by datname) from pg_database where datname like 'gbrain%'")
echo "primary_db_oids $PO"; echo "standby_db_oids $SO"; echo "oids_match $([ "$PO" = "$SO" ] && echo yes || echo NO)"
echo "standby_serves_green $(ss -d gbrain -c "select value from config where key='version'") (344 = green)"
echo "standby_still_in_recovery $(ss -d postgres -c 'select pg_is_in_recovery()')"
# and the negative: a readback taken BEFORE replay reaches the LSN must not pass (pause replay, rename again, check, resume)
ss -d postgres -c "select pg_wal_replay_pause()" >/dev/null
PG=$P OWNER=gbrain bash "$(dirname "$0")/80-rename.sh" gbrain_v048 gbrain_v060 > "$R/rename-back.out"
LSN2=$(awk -F'|' '/^RENAME_LSN/{print $2}' "$R/rename-back.out")
echo "paused_standby_past_second_rename $(ss -d postgres -c "select pg_last_wal_replay_lsn() >= '$LSN2'::pg_lsn") (f expected: the check catches a lagging standby)"
ss -d postgres -c "select pg_wal_replay_resume()" >/dev/null
DK rm -f "$S" "$P" >/dev/null; DK run --rm -v "$R":/r --entrypoint rm "$PGIMG" -rf /r/pdata /r/sdata
echo "drill_cleanup containers_left $(DK ps -a --filter name=$CARD-sb --format '{{.Names}}' | wc -l)"
