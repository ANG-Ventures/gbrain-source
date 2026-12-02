#!/bin/bash
# t85/v2/51-fence-test.sh: prove the content-write fence (50-fence.sql) on a scratch copy with the REAL build of that
# side: reads work, a page write fails loudly at the writer, an operational write still lands, fence_off restores writes.
# Usage: 51-fence-test.sh <db> <appdir> <label>      e.g. blue_t $D/app048 v048   |   gbrain_v060 $D/app v060
. "$(dirname "$0")/lib.sh"
db=$1; export APP=$2; label=$3
probe="t85-fence-probe/$label-$$"
md=$'---\ntitle: t85 fence probe\ntype: note\n---\n\nsynthetic probe page written by card t_f628f63e (rehearsal only).\n'
chk() { printf '%s %-34s %s\n' "$label" "$1" "$2"; }
q "$db" -f /dev/stdin <"$(dirname "$0")/50-fence.sql" >/dev/null
chk fence_on_tables "$(q "$db" -c "select t85_fence_on('t_f628f63e')")"
chk fence_status "$(q "$db" -c "select * from t85_fence_status()")"
n=$(app "$db" src/cli.ts search "incident review prism" --limit 5 --json 2>/dev/null | python3 -c 'import sys,json; r=sys.stdin.read(); i=0 if r.startswith("[") else r.find("\n[")+1; print(len(json.loads(r[i:])))' || echo ERR)
chk "F2 read (search rows)" "$n"
rc=0; out=$(printf '%s' "$md" | appi "$db" src/cli.ts put "$probe" 2>&1) || rc=$?
chk "F3 page write rc" "$rc $(printf '%s' "$out" | grep -o 'gbrain maintenance fence[^,]*' | head -1)"
chk "F3 probe page rows" "$(q "$db" -c "select count(*) from pages where slug='$probe'")"
e=$(q "$db" -c "update pages set title=title where id=(select min(id) from pages)" 2>&1 || true)
chk "F4 raw content UPDATE" "$(printf '%s' "$e" | grep -o 'ERROR: *gbrain maintenance fence[^,]*' | head -1)"
chk "F4 operational INSERT" "$(q "$db" -c "insert into mcp_request_log(operation,status) values('t85_fence_probe','success') returning 'inserted'" 2>&1 | head -1)"
q "$db" -c "delete from mcp_request_log where operation='t85_fence_probe'" >/dev/null
chk fence_off_tables "$(q "$db" -c "select t85_fence_off()")"
rc=0; out=$(printf '%s' "$md" | appi "$db" src/cli.ts put "$probe" 2>&1) || rc=$?
chk "F5 write after fence_off rc" "$rc"
chk "F5 probe page rows" "$(q "$db" -c "select count(*) from pages where slug='$probe' and deleted_at is null")"
app "$db" src/cli.ts delete "$probe" >/dev/null 2>&1 || true
q "$db" -c "delete from pages where slug='$probe'" >/dev/null 2>&1 || true
chk "F6 cleanup probe rows" "$(q "$db" -c "select count(*) from pages where slug='$probe'")"
