#!/bin/bash
# t85/v3/80-rename.sh: the cutover (and the pre-lift rollback) is a DATABASE RENAME, one transaction, connections refused
# while it runs: IN becomes `gbrain`, the current `gbrain` becomes OUT and stays closed. Every caller keeps naming
# `gbrain`. Prints the WAL LSN right after the commit (RENAME_LSN: the standby must replay past it) and both databases'
# OIDs (the standby must read the same). On a failed rename (e.g. OUT already exists) the transaction rolls back and the
# original `gbrain` is reopened, so the failure leaves the serving database as it was (the outside read: a collision
# left both closed). Run as the owner (gbrain_owner in the window). Usage: 80-rename.sh <IN> <OUT>
. "$(dirname "$0")/lib.sh"
IN=$1; OUT=$2
[ -z "$(qo postgres -c "select 1 from pg_database where datname='$OUT'")" ] || { echo "refused: $OUT already exists"; exit 3; }
[ -n "$(qo postgres -c "select 1 from pg_database where datname='$IN'")" ] || { echo "refused: no $IN"; exit 3; }
qo postgres -c "alter database gbrain with allow_connections false" -c "alter database $IN with allow_connections false" \
  -c "select 'terminated', count(pg_terminate_backend(pid)) from pg_stat_activity where datname in ('gbrain','$IN') and pid<>pg_backend_pid()"
if ! qo postgres -c "begin" -c "alter database gbrain rename to $OUT" -c "alter database $IN rename to gbrain" -c "commit"; then
  qo postgres -c "alter database gbrain with allow_connections true"
  echo "RENAME FAILED: rolled back, original gbrain reopened"; exit 1
fi
qo postgres -c "alter database gbrain with allow_connections true"
qo postgres -c "select 'RENAME_LSN', pg_current_wal_lsn()"
qo postgres -c "select 'db', oid, datname, datallowconn from pg_database where datname in ('gbrain','$OUT') order by datname"
qo gbrain -c "select 'serving_version', value from config where key='version'"
