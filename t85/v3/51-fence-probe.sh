#!/bin/bash
# t85/v3/51-fence-probe.sh: prove both fence layers on a database, as the application (the name `gbrain` while the window
# role is swapped in) and as the owner (gbrain_owner, OID 10). Every probe prints REFUSED or OK with the server's error
# class; nothing is left behind (operational probe row deleted, sequence put back with setval).
# Usage: 51-fence-probe.sh <db> [content_table=pages] [content_seq=pages_id_seq]
. "$(dirname "$0")/lib.sh"
db=$1; T=${2:-pages}; S=${3:-pages_id_seq}
p() {  # role label sql... -> one line: OK <first output line> | REFUSED <error class>
  local role=$1 label=$2; shift 2; local out rc=0
  out=$(DK exec -i "$PG" psql -X -At -v ON_ERROR_STOP=1 -U "$role" -d "$db" "$@" 2>&1) || rc=$?
  if [ $rc = 0 ]; then printf '%-8s %-44s OK %s\n' "$role" "$label" "$(printf '%s' "$out" | head -1 | cut -c1-60)"
  else printf '%-8s %-44s REFUSED %s\n' "$role" "$label" "$(printf '%s' "$out" | grep -o -E 'ERROR: +[^(]{0,90}' | head -1)"; fi
}
A=gbrain; O=gbrain_owner
# a fenced table no foreign key references (TRUNCATE of a referenced table is refused by Postgres before any trigger)
T2=$(qo "$db" -c "select x.rel from t85_fence_targets() x where x.nsp='public' and not exists (select 1 from pg_constraint k where k.contype='f' and k.confrelid=format('public.%I', x.rel)::regclass) order by 1 limit 1")
seq0=$(qo "$db" -c "select last_value||','||is_called from $S")
echo "== $db: application role (restricted, holds the name gbrain)"
p $A "read: count live pages" -c "select count(*) from $T where deleted_at is null"
p $A "content INSERT" -c "insert into $T(slug) values('t85-probe/app')"
p $A "content UPDATE" -c "update $T set title=title where id=(select min(id) from $T)"
p $A "content DELETE" -c "delete from $T where false"
p $A "TRUNCATE (unreferenced table $T2)" -c "truncate public.$T2"
p $A "COPY into content table" -c "copy $T(slug) from program 'true'"
p $A "nextval on a content sequence" -c "select nextval('$S')"
p $A "CREATE TABLE after the fence" -c "create table public.t85_probe_after(x int)"
p $A "CREATE SCHEMA" -c "create schema t85_probe_schema"
p $A "SET session_replication_role=replica" -c "set session_replication_role = replica"
p $A "ALTER TABLE ... DISABLE TRIGGER" -c "alter table $T disable trigger all"
p $A "operational INSERT (mcp_request_log)" -c "insert into mcp_request_log(operation,status) values('t85_fence_probe','success') returning 'inserted'"
echo "== $db: owner (OID 10, superuser; operator only during the window)"
p $O "content INSERT" -c "insert into $T(slug) values('t85-probe/owner')"
p $O "COPY into content table" -c "copy $T(slug) from program 'true'"
p $O "TRUNCATE (unreferenced table $T2)" -c "truncate public.$T2"
p $O "CREATE TABLE after the fence" -c "create table public.t85_probe_after(x int)"
p $O "ALTER TABLE ... DISABLE TRIGGER" -c "alter table $T disable trigger all"
p $O "nextval (allocator only, put back below)" -c "select nextval('$S')"
qo "$db" -c "select setval('$S', split_part('$seq0',',',1)::bigint, split_part('$seq0',',',2)::boolean)" >/dev/null
qo "$db" -c "delete from mcp_request_log where operation='t85_fence_probe'" >/dev/null
echo "sequence_restored $( [ "$(qo "$db" -c "select last_value||','||is_called from $S")" = "$seq0" ] && echo yes || echo NO )"
echo "probe_rows_left $(qo "$db" -c "select (select count(*) from $T where slug like 't85-probe/%') + (select count(*) from mcp_request_log where operation='t85_fence_probe')")"
