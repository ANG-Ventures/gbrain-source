#!/usr/bin/env bash
# t85/v3.2/rollback.sh: R1, STATE-AWARE (card t_d6ce2b68, fix 2). Works from any point before the lift: after step 11
# (server stopped, nothing renamed), 12 (renamed, STACK at P), 13 (NEW running), 14, 15 (nas-fleet repinned), and from
# any half-done state of those, including its own interruption (re-run it).
# Refused after the lift (LIFT in the receipt, or green unfenced while it serves as gbrain): fix forward.
# It READS the state first, then, skipping what is already true:
#   1 stop the Studio's server and cron (whatever revision they run)
#   2 rename back in one transaction: blue (BLUE_OID) -> gbrain, open; green (GREEN_OID) -> gbrain_v060, closed
#   3 STACK back to OLD_SHA (the checkout and its rendered .env)
#   4 blue: schema 147 and the step-4 fingerprint; fence off + 74-fence-drop.sql (blue takes writes again)
#   5 OLD up, guarded (blue's OID + 147 + OLD), postgres untouched
#   6 ARMED and the two hermes crons back to EXACTLY what the preflight recorded (armed/paused, scheduled/paused)
#   7 ROLLBACK_LSN; nas-fleet: canonical checkout back to NAS_OLD_SHA and its containers repinned to OLD (only if
#     step 15 moved them), replay past ROLLBACK_LSN, same OIDs, `standby status --host nas-fleet`
#   8 release the swap freeze on both hosts (only after 7 verified)
. "$(dirname "$0")/w-lib.sh"
V32=$(cd "$(dirname "$0")" && pwd)
B=$(need BLUE_OID); G=$(need GREEN_OID); OLD_SHA=$(need OLD_SHA); OLD_REV=$(need OLD_REV); NAS_OLD=$(need NAS_OLD_SHA)
wstate | tee -a "$W/window.log"
[ -z "$(wget_ LIFT)" ] || die "LIFT is recorded ($(wget_ LIFT)): after the point of no return there is no rollback; fix forward"
if [ "$(db_name "$G")" = gbrain ] && [ "$(db_open "$G")" = true ]; then
  case $(fence_state gbrain) in *"|0|"*"|t") ;; *) die "green serves as gbrain UNFENCED ($(fence_state gbrain)): past the lift, fix forward";; esac
fi
freeze_required

# 1
for s in server cron; do
  read -r a r < <(svc_state "$s")
  [ "$a" = running ] && { say "R1.1: stop $s ($r)"; GCTL compose --host studio --allow-prod -- stop "$s"; } || say "R1.1: $s not running ($a)"
done
# 2
rename_to gbrain true gbrain_v060 false || die "R1.2: rename back did not complete (state above); re-run rollback.sh"
# 3
if [ "$(stack_sha)" != "$OLD_SHA" ]; then say "R1.3: STACK -> OLD ${OLD_SHA:0:12}"; git -C "$STACK_ROOT" checkout -q --detach "$OLD_SHA"; fi
[ "$(stack_rev)" = "$OLD_REV" ] || die "R1.3: STACK at OLD_SHA pins $(stack_rev), not OLD_REV"
GCTL render --host studio
# 4
[ "$(PG gbrain -c "select value from config where key='version'")" = 147 ] || die "R1.4: gbrain is not schema 147"
bfp=$(wget_ BLUE_FP)
if [ -n "$bfp" ]; then fp=$(fp_of gbrain); [ "$fp" = "$bfp" ] || die "R1.4: blue fingerprint $fp != BLUE_FP $bfp"; say "R1.4: blue fingerprint = BLUE_FP"; fi
if [ "$(fence_state gbrain)" != none ]; then
  PG gbrain -c "select 'fence_off', t85_fence_off()" >/dev/null
  PG gbrain -f - <"$V32/74-fence-drop.sql" | sed 's/^/R1.4: /'
fi
[ "$(fence_state gbrain)" = none ] || die "R1.4: fence objects remain on blue"
# 5
read -r a r < <(svc_state server)
if [ "$a" = running ] && [ "$r" = "$OLD_REV" ]; then say "R1.5: OLD already runs"; else up_guarded; fi
# 6
want=$(need ARMED_PRE); [ "$(armed_get)" = "$want" ] || armed_set "$want"; say "R1.6: ARMED $(armed_get) (pre-window $want)"
for j in $VCRONS; do
  want=$(need "VCRON_$j"); now=$(vcron_get "$j")
  if [ "$now" != "$want" ]; then vcron_set "$j" "$want"; fi
  say "R1.6: hermes cron $j $(vcron_get "$j") (pre-window $want)"
done
# 7
L=$(PG postgres -c 'select pg_current_wal_lsn()'); wset ROLLBACK_LSN "$L"
if [ "$(nas_sha)" != "$NAS_OLD" ]; then
  say "R1.7: nas-fleet canonical $(nas_sha | cut -c1-12) -> NAS_OLD ${NAS_OLD:0:12}"
  NAS "git -C $NAS_ROOT checkout -q --detach $NAS_OLD"
fi
for s in server cron; do
  read -r a r < <(nas_svc "$s")
  if [ "$r" != "$OLD_REV" ]; then say "R1.7: nas $s at $r: repin to OLD"; NASCTL standby repin --host nas-fleet || die "R1.7: repin failed"; break; fi
done
t=0
while :; do
  r=$(NASPG -c "select left(pg_is_in_recovery()::text,1)||' '||left((pg_last_wal_replay_lsn() >= '$L'::pg_lsn)::text,1)")
  [ "$r" = "t t" ] && break
  t=$((t+5)); [ $t -le "${REPLAY_TIMEOUT:-600}" ] || die "R1.7: standby has not replayed past ROLLBACK_LSN $L ($r)"
  sleep 5
done
a=$(PG postgres -c "select string_agg(datname||'='||oid||':'||datallowconn, ',' order by datname) from pg_database where datname like 'gbrain%'")
b=$(NASPG -c "select string_agg(datname||'='||oid||':'||datallowconn, ',' order by datname) from pg_database where datname like 'gbrain%'")
say "R1.7: standby replayed past ROLLBACK_LSN $L; studio $a; nas $b"
[ "$a" = "$b" ] || die "R1.7: standby databases differ"
for s in server cron; do read -r a r < <(nas_svc "$s"); [ "$r" = "$OLD_REV" ] || die "R1.7: nas $s is $r, not OLD"; done
NASCTL standby status --host nas-fleet || die "R1.7: standby not FRESH/ELIGIBLE"
# 8
bash "$V32/preflight.sh" release
wset ROLLED_BACK "$(ts)"
wstate | tee -a "$W/window.log"
say "R1: done. Readbacks next (RUNBOOK R1): v0.48 search rows, a v0.48 put + delete rc 0."
