#!/bin/bash
# t85/v2/82-lift-drill.sh: second half of the cutover drill (80-cutover-drill.sh): green is `gbrain`, blue is
# `gbrain_v048` (closed). Lift green's fence, take DB-only writes on green (create, update, delete), roll back
# (rename) and replay them onto blue with 81-rollback-replay.sh. Puts use --force where a page exists: an agent's
# put_page passes the revision it read; the drill has no reader, and the revision is not what is being tested.
. "$(dirname "$0")/lib.sh"
V2=$(dirname "$0"); A048=$D/app048; A060=$D/app
chk() { printf '%-38s %s\n' "$1" "$2"; }
ver() { q "$1" -c "select value from config where key='version'"; }
swap() {
  local in=$1 out=$2
  q postgres -c "alter database gbrain with allow_connections false" -c "alter database $in with allow_connections false" \
    -c "select count(pg_terminate_backend(pid)) from pg_stat_activity where datname in ('gbrain','$in') and pid<>pg_backend_pid()" >/dev/null
  q postgres -c "begin" -c "alter database gbrain rename to $out" -c "alter database $in rename to gbrain" -c "commit" >/dev/null
  q postgres -c "alter database gbrain with allow_connections true" >/dev/null
}
phase lift
# resumable: if blue is `gbrain` (an earlier run rolled back), cut over again first
if [ "$(ver gbrain)" = 147 ]; then q postgres -c "alter database gbrain_v060 with allow_connections true" >/dev/null; swap gbrain_v060 gbrain_v048; fi
chk "gbrain version at lift" "$(ver gbrain)"
chk "green fence off (tables)" "$(q gbrain -c "select t85_fence_off()")"
# two pages that existed before the window (on blue, and on green through the copy): put on both sides first
q postgres -c "alter database gbrain_v048 with allow_connections true" >/dev/null
# a re-run starts from no drill pages on either side (rehearsal-only reset)
# blue is fenced since the window opened; the two "pre-window" pages are simulated by lifting its fence for the setup only
blue_fenced=$(q gbrain_v048 -c "select count(*) from pg_proc where proname='t85_fence_off'")
[ "$blue_fenced" = 1 ] && q gbrain_v048 -c "select 'blue_fence_off_for_setup', t85_fence_off()"
for db in gbrain_v048 gbrain; do q "$db" -c "delete from pages where slug like 't85-drill/%'" >/dev/null; done
for side in "gbrain_v048 $A048" "gbrain $A060"; do set -- $side
  printf -- '---\ntitle: t85 drill updated\n---\n\nversion one\n' | APP=$2 appi "$1" src/cli.ts put t85-drill/updated >/dev/null
  printf -- '---\ntitle: t85 drill deleted\n---\n\nto be deleted\n' | APP=$2 appi "$1" src/cli.ts put t85-drill/deleted >/dev/null
done
[ "$blue_fenced" = 1 ] && q gbrain_v048 -c "select 'blue_fence_on_again', t85_fence_on('t_f628f63e')"
q postgres -c "alter database gbrain_v048 with allow_connections false" >/dev/null
sleep 1; LIFT=$(q gbrain -c "select now()"); sleep 1
# DB-only writes on green after the lift: create, update, delete (synthetic probe pages, MCP-equivalent CLI writes)
printf -- '---\ntitle: t85 drill created\n---\n\ncreated on green after the lift\n' | APP=$A060 appi gbrain src/cli.ts put t85-drill/created >/dev/null
printf -- '---\ntitle: t85 drill updated\n---\n\nversion two, written on green after the lift\n' | APP=$A060 appi gbrain src/cli.ts put --force t85-drill/updated >/dev/null
APP=$A060 app gbrain src/cli.ts delete --force t85-drill/deleted >/dev/null
chk "green writes since lift (ledger rows)" "$(q gbrain -c "select count(*) from pages where updated_at > '$LIFT' or deleted_at > '$LIFT'")"
phase rollback_L; t0
swap gbrain_v048 gbrain_v060
bash "$V2/81-rollback-replay.sh" gbrain_v060 gbrain "$LIFT"
t1 rollback_L
chk "after rollback L: gbrain version" "$(ver gbrain)"
