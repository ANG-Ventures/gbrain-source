#!/bin/bash
# t85/v2/92-final.sh: the last e2e step (R15): final cutover state, remove the fence functions, final schema compare.
. "$(dirname "$0")/lib.sh"
V2=$(dirname "$0")
step() { printf '\n%s ===== %s\n' "$(date -Is)" "$*"; }
step "R15 final cutover state + remove the fence functions from green"
q postgres -c "alter database gbrain_v060 with allow_connections true" >/dev/null
bash -c ". $V2/lib.sh; q postgres -c \"alter database gbrain with allow_connections false\" -c \"alter database gbrain_v060 with allow_connections false\" -c \"select count(pg_terminate_backend(pid)) from pg_stat_activity where datname in ('gbrain','gbrain_v060') and pid<>pg_backend_pid()\" >/dev/null; q postgres -c begin -c \"alter database gbrain rename to gbrain_v048\" -c \"alter database gbrain_v060 rename to gbrain\" -c commit >/dev/null; q postgres -c \"alter database gbrain with allow_connections true\" >/dev/null"
q gbrain -c "select 'serving_version', value from config where key='version'"
q gbrain -f /dev/stdin <"$V2/74-fence-drop.sql"
DK exec "$PG" pg_dump -s -O -x -U gbrain -d gbrain >"$D/logs/schema/final.schema.sql"
python3 "$V2/71-schema-compare.py" "$D/logs/schema/fresh.schema.sql" "$D/logs/schema/final.schema.sql" | grep -E '^(object_keys|summary|only_|changed_real|equal_)'
