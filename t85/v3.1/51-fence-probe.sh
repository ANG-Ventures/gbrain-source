#!/bin/bash
# t85/v3.1/51-fence-probe.sh: prove the trigger fence on a database AS THE APPLICATION, which in v3.1 is the owner
# (`gbrain`, OID 10, bootstrap superuser; no role rename). Every write probe must be REFUSED by the fence; the
# operational allowlist must stay writable; reads must work. Each probe prints REFUSED or OK with the server's error.
# Nothing is left behind (operational probe row deleted, sequence put back with setval).
# The two accepted limits are probed too and print OK by design:
#   SET session_replication_role = replica  (superuser may set it; with it the triggers do not fire: probed, rolled back)
#   nextval                                 (allocator state only; put back below)
# Usage: 51-fence-probe.sh <db> [content_table=pages] [content_seq=pages_id_seq]
. "$(dirname "$0")/lib.sh"
db=$1; T=${2:-pages}; S=${3:-pages_id_seq}
p() {  # label sql... -> one line: OK <first output line> | REFUSED <error class>
  local label=$1; shift; local out rc=0
  out=$(DK exec -i "$PG" psql -X -At -v ON_ERROR_STOP=1 -U "$APPROLE" -d "$db" "$@" 2>&1) || rc=$?
  if [ $rc = 0 ]; then printf '%-8s %-50s OK %s\n' "$APPROLE" "$label" "$(printf '%s' "$out" | head -1 | cut -c1-60)"
  else printf '%-8s %-50s REFUSED %s\n' "$APPROLE" "$label" "$(printf '%s' "$out" | grep -o -E 'ERROR: +[^(]{0,90}' | head -1)"; fi
}
# a fenced table no foreign key references (TRUNCATE of a referenced table is refused by Postgres before any trigger)
T2=$(q "$db" -c "select x.rel from t85_fence_targets() x where x.nsp='public' and not exists (select 1 from pg_constraint k where k.contype='f' and k.confrelid=format('public.%I', x.rel)::regclass) order by 1 limit 1")
seq0=$(q "$db" -c "select last_value||','||is_called from $S")
fp0=$(q "$db" -c "select count(*)||':'||md5(string_agg(id::text||coalesce(content_hash,''),',' order by id)) from $T")
echo "== $db: the application = the owner (gbrain, oid10=$(q "$db" -c "select (oid=10)||',super='||rolsuper from pg_roles where rolname=current_user"))"
p "read: count live pages"                    -c "select count(*) from $T where deleted_at is null"
p "content INSERT"                             -c "insert into $T(slug) values('t85-probe/app')"
p "content UPDATE"                             -c "update $T set title=title where id=(select min(id) from $T)"
p "content DELETE (zero rows)"                 -c "delete from $T where false"
p "TRUNCATE (unreferenced table $T2)"          -c "truncate public.$T2"
p "COPY into content table"                    -c "copy $T(slug) from program 'true'"
p "INSERT ... ON CONFLICT DO NOTHING"          -c "insert into $T(slug) values('t85-probe/app2') on conflict do nothing"
p "MERGE into content table"                   -c "merge into $T t using (select 1 x) s on false when not matched then insert (slug) values ('t85-probe/merge')"
p "CREATE TABLE after the fence"               -c "create table public.t85_probe_after(x int)"
p "CREATE SCHEMA"                              -c "create schema t85_probe_schema"
p "CREATE INDEX"                               -c "create index t85_probe_idx on $T(id)"
p "ALTER TABLE ... DISABLE TRIGGER"            -c "alter table $T disable trigger all"
p "DROP TRIGGER (the fence's own)"             -c "drop trigger t85_maintenance_fence on $T"
p "operational INSERT (mcp_request_log)"       -c "insert into mcp_request_log(operation,status) values('t85_fence_probe','success') returning 'inserted'"
p "operational DELETE (mcp_request_log)"       -c "delete from mcp_request_log where operation='t85_fence_probe' returning 'deleted'"
echo "-- accepted limits (OK by design; documented in RUNBOOK v3.1 'The fence and its two limits')"
p "LIMIT nextval (allocator only, put back below)" -c "select nextval('$S')"
p "LIMIT session_replication_role=replica (rolled back)" -c "begin" -c "set local session_replication_role = replica" -c "insert into $T(slug) values('t85-probe/replica') returning 'landed_in_txn'" -c "rollback"
q "$db" -c "select setval('$S', split_part('$seq0',',',1)::bigint, split_part('$seq0',',',2)::boolean)" >/dev/null
echo "sequence_restored $( [ "$(q "$db" -c "select last_value||','||is_called from $S")" = "$seq0" ] && echo yes || echo NO )"
echo "content_unchanged $( [ "$(q "$db" -c "select count(*)||':'||md5(string_agg(id::text||coalesce(content_hash,''),',' order by id)) from $T")" = "$fp0" ] && echo yes || echo NO )"
echo "probe_rows_left $(q "$db" -c "select (select count(*) from $T where slug like 't85-probe/%') + (select count(*) from mcp_request_log where operation='t85_fence_probe')")"
echo "fence_status $(q "$db" -c "select * from t85_fence_status()")"
