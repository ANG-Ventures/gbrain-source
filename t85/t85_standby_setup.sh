#!/bin/bash
# t_85e7b5f0 step 6: primary C (pristine live copy) + streaming hot standby D (pg_basebackup, slot), same image/settings
# shape as the live pair (pg16, wal_level replica, max_slot_wal_keep_size 8GB).
set -u
S=/srv/ci/scratch/t_85e7b5f0
IMG=pgvector/pgvector:pg16@sha256:1d533553fefe4f12e5d80c7b80622ba0c382abb5758856f52983d8789179f0fb
LOG=$S/standby/setup.log; mkdir -p $S/standby; : > $LOG
docker rm -f t85-pg-c t85-pg-d >/dev/null 2>&1
docker run --rm -v $S:/w alpine sh -c 'rm -rf /w/pgdata-c /w/pgdata-d; cp -a /w/pgdata-pristine /w/pgdata-c; mkdir -p /w/pgdata-d; chown 999:999 /w/pgdata-d; chmod 700 /w/pgdata-d' >> $LOG 2>&1
docker run -d --name t85-pg-c --label t85=scratch --shm-size=8g --memory=20g --cpus=8 -v $S/pgdata-c:/var/lib/postgresql/data \
  -p 127.0.0.1:25435:5432 $IMG -c shared_buffers=4GB -c maintenance_work_mem=2GB -c max_wal_size=16GB \
  -c wal_level=replica -c max_wal_senders=10 -c max_replication_slots=10 -c max_slot_wal_keep_size=8GB >> $LOG 2>&1
for i in $(seq 1 60); do docker exec t85-pg-c pg_isready -U gbrain >/dev/null 2>&1 && break; sleep 2; done; sleep 3
docker exec t85-pg-c psql -X -At -U gbrain -d gbrain -c "select pg_create_physical_replication_slot('gbrain_standby_test')" >> $LOG 2>&1
t0=$(date +%s)
docker run --rm --network container:t85-pg-c -u 999:999 -v $S/pgdata-d:/out $IMG \
  pg_basebackup -h 127.0.0.1 -p 5432 -U gbrain -D /out -X stream -R -S gbrain_standby_test >> $LOG 2>&1
echo "basebackup rc=$? seconds=$(( $(date +%s)-t0 ))" >> $LOG
docker run -d --name t85-pg-d --label t85=scratch --shm-size=4g --memory=16g --cpus=4 --network container:t85-pg-c \
  -v $S/pgdata-d:/var/lib/postgresql/data $IMG -c port=5433 -c hot_standby=on -c shared_buffers=2GB >> $LOG 2>&1
sleep 15
docker exec t85-pg-c psql -X -At -U gbrain -d gbrain -c "select application_name, state, sync_state from pg_stat_replication; select slot_name, active, wal_status from pg_replication_slots" >> $LOG 2>&1
docker exec t85-pg-d psql -X -At -p 5433 -U gbrain -d gbrain -c "select pg_is_in_recovery(), (select value from config where key='version'), (select count(*) from pages)" >> $LOG 2>&1
echo SETUP_DONE >> $LOG
