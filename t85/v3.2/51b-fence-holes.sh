#!/bin/bash
# t85/v3.1/51b-fence-holes.sh: the four holes the outside read found in v2's fence, on a scratch database that HAS the
# shapes the live census does not (a partitioned table with a child, a second schema with a base table), so the v3 fence
# is proved on them rather than argued away. Live census 2026-12-02: 0 child partitions, 0 partitioned tables, schemas =
# public only, 42 sequences, 70 base tables. v3.1: one role, the application = the owner (gbrain, OID 10), so the
# trigger fence is the only layer and must refuse every hole for it. Drops its database at the end.
. "$(dirname "$0")/lib.sh"
db=t85_fenceprobe
p() { local role=$1 label=$2; shift 2; local out rc=0
  out=$(DK exec -i "$PG" psql -X -At -v ON_ERROR_STOP=1 -U "$role" -d "$db" "$@" 2>&1) || rc=$?
  if [ $rc = 0 ]; then printf '%-13s %-40s OK %s\n' "$role" "$label" "$(printf '%s' "$out" | head -1 | cut -c1-50)"
  else printf '%-13s %-40s REFUSED %s\n' "$role" "$label" "$(printf '%s' "$out" | grep -o -E 'ERROR: +[^(]{0,90}' | head -1)"; fi; }
qo postgres -c "drop database if exists $db" -c "create database $db" >/dev/null
qo "$db" -c "create table public.parent(x int) partition by range (x)" -c "create table public.child partition of public.parent for values from (0) to (100)" \
  -c "create schema other" -c "create table other.t(x int)" -c "create sequence public.s" >/dev/null
qo "$db" -f /dev/stdin <"$(dirname "$0")/50-fence.sql" >/dev/null
echo "fence_on_targets $(qo "$db" -c "select t85_fence_on('$CARD')")"
echo "fence_status $(qo "$db" -c "select * from t85_fence_status()")"
for r in gbrain; do
  p $r "INSERT via the partitioned parent" -c "insert into public.parent values (1)"
  p $r "INSERT directly into the child partition" -c "insert into public.child values (2)"
  p $r "INSERT into a second-schema table" -c "insert into other.t values (3)"
  p $r "CREATE TABLE after the fence" -c "create table public.after_fence(x int)"
  p $r "nextval on a sequence" -c "select nextval('public.s')"
done
echo "rows_landed $(qo "$db" -c "select (select count(*) from public.parent) + (select count(*) from other.t)")"
echo "tables_after $(qo "$db" -c "select count(*) from pg_class where relname='after_fence'")"
qo postgres -c "drop database $db" >/dev/null && echo "scratch_db_dropped yes"
