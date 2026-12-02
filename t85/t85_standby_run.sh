#!/bin/bash
# t_85e7b5f0 step 6: upgrade primary C while hot standby D streams; record WAL volume and replay lag.
set -u
S=/srv/ci/scratch/t_85e7b5f0; O=$S/standby
q() { docker exec t85-pg-c psql -X -At -U gbrain -d gbrain -c "$1"; }
LSN0=$(q "select pg_current_wal_lsn()"); echo "lsn0=$LSN0 at $(date -u +%T)" > $O/run.log
( while [ ! -f $O/stop ]; do
    echo "$(date -u +%T) $(q "select coalesce(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn),-1)::bigint, state from pg_stat_replication" | tr '\n' ' ') slot=$(q "select wal_status||':'||coalesce(safe_wal_size::text,'') from pg_replication_slots where slot_name='gbrain_standby_test'")" >> $O/lag.log
    sleep 5; done ) &
MON=$!
q "update config set value='145' where key='version'" >> $O/run.log
run() { docker run --rm --network container:t85-pg-c -u $(id -u):$(id -g) -e HOME=/tmp -e GBRAIN_HOME=/gh \
  -e 'DATABASE_URL=postgresql://gbrain:t85scratch@127.0.0.1:5432/gbrain?sslmode=disable' \
  -v $S/new:/app:ro -v $S/gh-new:/gh -w /app oven/bun:1.4.4-debian bun src/cli.ts "$@"; }
t0=$(date +%s); run init --migrate-only --non-interactive > $O/migrate.out 2>&1; echo "migrate rc=$? s=$(( $(date +%s)-t0 ))" >> $O/run.log
LSN1=$(q "select pg_current_wal_lsn()"); echo "lsn1=$LSN1 wal_bytes_migrate=$(q "select pg_wal_lsn_diff('$LSN1','$LSN0')::bigint")" >> $O/run.log
t0=$(date +%s); run projections drain --concurrency 8 > $O/drain.out 2>&1; echo "drain rc=$? s=$(( $(date +%s)-t0 ))" >> $O/run.log
LSN2=$(q "select pg_current_wal_lsn()"); echo "lsn2=$LSN2 wal_bytes_drain=$(q "select pg_wal_lsn_diff('$LSN2','$LSN1')::bigint")" >> $O/run.log
for i in $(seq 1 60); do
  L=$(q "select coalesce(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn),-1)::bigint from pg_stat_replication"); [ "${L:-1}" = 0 ] && break; sleep 5; done
echo "final_lag_bytes=$L" >> $O/run.log
touch $O/stop; wait $MON
docker exec t85-pg-d psql -X -At -p 5433 -U gbrain -d gbrain -c "select pg_is_in_recovery(), (select value from config where key='version'), (select count(*) from pages), (select count(*) from content_chunks)" >> $O/run.log 2>&1
q "select (select value from config where key='version'), (select count(*) from pages), (select count(*) from content_chunks)" >> $O/run.log
echo DONE >> $O/run.log
