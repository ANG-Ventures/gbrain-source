#!/bin/bash
# t85/v2/80-cutover-drill.sh: step 5 on the rehearsal cluster. The cutover is a DATABASE RENAME while every client is
# off, so no caller changes its target: server, cron, pg-backup, host CLI, the digest's psql, the swap/standby probes all
# keep naming `gbrain` (and the physical standby replays the catalog rename). Then a rollback drill in each of the two
# states that matter:
#   H  green serving, still FENCED (no content write accepted yet): rollback = rename back; nothing can be lost.
#   L  fence lifted, green took DB-only writes (create, update, delete): rollback = rename back + replay the pages
#      written on green since the lift, read with the v0.60 build and written with the v0.48 build (rollback-replay.sh).
# Needs: blue `gbrain` (pre-upgrade copy), green `gbrain_v060` (built + verified), app048 (v0.48 build), app (v0.60).
. "$(dirname "$0")/lib.sh"
V2=$(dirname "$0")
A048=$D/app048; A060=$D/app
chk() { printf '%-38s %s\n' "$1" "$2"; }
ver() { q "$1" -c "select value from config where key='version'"; }
fp() {  # content fingerprint of a db: live pages + md5 over (source, slug, content_hash) - no text leaves the cluster
  q "$1" -c "select count(*)||' '||md5(string_agg(source_id||'/'||slug||':'||coalesce(content_hash,''), ',' order by source_id, slug)) from pages where deleted_at is null"; }
swap() {  # $1 -> gbrain, gbrain -> $2 ; all clients off, connections refused during the rename
  local in=$1 out=$2
  q postgres -c "alter database gbrain with allow_connections false" -c "alter database $in with allow_connections false" \
    -c "select count(pg_terminate_backend(pid)) from pg_stat_activity where datname in ('gbrain','$in') and pid<>pg_backend_pid()" >/dev/null
  q postgres -c "begin" -c "alter database gbrain rename to $out" -c "alter database $in rename to gbrain" -c "commit" >/dev/null
  q postgres -c "alter database gbrain with allow_connections true" >/dev/null   # $out stays closed: nothing writes to it
}
phase cutover_prepare
chk "blue version / fingerprint" "$(ver gbrain) / $(fp gbrain)"
q gbrain_v060 -f /dev/stdin <"$V2/50-fence.sql" >/dev/null
chk "green fence on (tables)" "$(q gbrain_v060 -c "select t85_fence_on('t_f628f63e')")"
chk "green version" "$(ver gbrain_v060)"
BLUE_FP=$(fp gbrain)
phase cutover; t0
swap gbrain_v060 gbrain_v048
t1 cutover_rename
chk "after cutover: gbrain version" "$(ver gbrain)"
n=$(APP=$A060 app gbrain src/cli.ts search "incident review prism" --limit 5 --json 2>/dev/null | python3 -c 'import sys,json; r=sys.stdin.read(); i=0 if r.startswith("[") else r.find("\n[")+1; print(len(json.loads(r[i:])))' || echo ERR)
chk "v0.60 search on gbrain (rows)" "$n"
rc=0; printf -- '---\ntitle: t85 drill\n---\n\nprobe\n' | APP=$A060 appi gbrain src/cli.ts put t85-drill/held >/dev/null 2>&1 || rc=$?
chk "content write while held (rc!=0)" "$rc"
phase rollback_H; t0
swap gbrain_v048 gbrain_v060
t1 rollback_H_rename
chk "after rollback H: gbrain version" "$(ver gbrain)"
chk "blue fingerprint unchanged" "$([ "$(fp gbrain)" = "$BLUE_FP" ] && echo yes || echo NO)"
n=$(APP=$A048 app gbrain src/cli.ts search "incident review prism" --limit 5 --json 2>/dev/null | python3 -c 'import sys,json; r=sys.stdin.read(); i=0 if r.startswith("[") else r.find("\n[")+1; print(len(json.loads(r[i:])))' || echo ERR)
chk "v0.48 search on gbrain (rows)" "$n"
phase cutover_again
swap gbrain_v060 gbrain_v048
chk "gbrain version" "$(ver gbrain)"
phase lift
chk "green fence off (tables)" "$(q gbrain -c "select t85_fence_off()")"
# two pages that existed before the window (on blue, and on green through the copy): put on both sides first
q postgres -c "alter database gbrain_v048 with allow_connections true" >/dev/null
for side in "gbrain_v048 $A048" "gbrain $A060"; do set -- $side
  printf -- '---\ntitle: t85 drill updated\n---\n\nversion one\n' | APP=$2 appi "$1" src/cli.ts put t85-drill/updated >/dev/null
  printf -- '---\ntitle: t85 drill deleted\n---\n\nto be deleted\n' | APP=$2 appi "$1" src/cli.ts put t85-drill/deleted >/dev/null
done
q postgres -c "alter database gbrain_v048 with allow_connections false" >/dev/null
sleep 1; LIFT=$(q gbrain -c "select now()"); sleep 1
# DB-only writes on green after the lift: create, update, delete (synthetic probe pages, MCP-equivalent CLI writes)
printf -- '---\ntitle: t85 drill created\n---\n\ncreated on green after the lift\n' | APP=$A060 appi gbrain src/cli.ts put t85-drill/created >/dev/null
printf -- '---\ntitle: t85 drill updated\n---\n\nversion two, written on green after the lift\n' | APP=$A060 appi gbrain src/cli.ts put t85-drill/updated >/dev/null
APP=$A060 app gbrain src/cli.ts delete t85-drill/deleted >/dev/null 2>&1 || true
chk "green writes since lift (ledger rows)" "$(q gbrain -c "select count(*) from pages where updated_at > '$LIFT' or deleted_at > '$LIFT'")"
phase rollback_L; t0
swap gbrain_v048 gbrain_v060
bash "$V2/81-rollback-replay.sh" gbrain_v060 gbrain "$LIFT"
t1 rollback_L
chk "after rollback L: gbrain version" "$(ver gbrain)"
