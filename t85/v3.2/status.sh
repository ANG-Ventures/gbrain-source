#!/bin/bash
# t85/v3.1/status.sh: what the rehearsal cluster is doing right now (no row text).
. "$(dirname "$0")/lib.sh"
DK ps --filter name="$PG" --format '{{.Names}} {{.Status}}'
q postgres -c "select datname, pg_size_pretty(pg_database_size(datname)) from pg_database where datname not in ('template0','template1','postgres') order by 1"
q postgres -c "select datname, pid, state, extract(epoch from now()-query_start)::int, left(regexp_replace(query,'\s+',' ','g'),90) from pg_stat_activity where state<>'idle' and pid<>pg_backend_pid() order by 4 desc limit 12"
