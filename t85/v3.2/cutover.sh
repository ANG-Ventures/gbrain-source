#!/usr/bin/env bash
# t85/v3.2/cutover.sh: RUNBOOK v3.2 steps 11, 12, 13 and 15, STATE-AWARE (card t_d6ce2b68, fix 2).
#   cutover.sh --through 11|12|13|15
# Starts by READING the state (databases by OID, names, connection flags and schema versions; server and cron state
# and revision; STACK checkout and its pin; ARMED; nas-fleet's canonical checkout and containers; the freeze) and does
# only the steps not done yet, in order, up to --through. Re-run it after any interruption: every step reads its own
# end state first. Step 14 (acceptance) is the operator's, between `--through 13` and `--through 15`.
# `cutover.sh --accepted` records that step 14 passed; --through 15 refuses without it.
# Never past step 15: the lift (16) is the operator's single command, and a recorded LIFT makes this script refuse.
. "$(dirname "$0")/w-lib.sh"
THROUGH=
if [ "${1:-}" = --accepted ]; then wset STEP14 ok; exit 0; fi   # step 14 passed (the operator's acceptance)
[ "${1:-}" = --through ] && THROUGH=${2:-}
case $THROUGH in 11|12|13|15) ;; *) echo "usage: $0 --through 11|12|13|15  |  $0 --accepted (after step 14)"; exit 64 ;; esac
[ -z "$(wget_ LIFT)" ] || die "LIFT is recorded ($(wget_ LIFT)): past the point of no return, nothing to cut over"
B=$(need BLUE_OID); G=$(need GREEN_OID); M=$(need M); P=$(need P); OLD_REV=$(need OLD_REV)
wstate | tee -a "$W/window.log"
freeze_required

# ---- 11: blue's server stopped, no client session on either database
s11() {
  local sv cr n
  if [ "$(db_name "$G")" = gbrain ]; then say "11: green already serves as gbrain (past 12)"; return; fi
  read -r sv _ < <(svc_state server); read -r cr _ < <(svc_state cron)
  [ "$cr" != running ] || die "the cron container runs: step 2 is not done"
  [ "$(armed_get)" = disarmed ] || die "ARMED is present: step 2 is not done"
  [ "$sv" != running ] && say "11: server already stopped" || { say "11: stop blue's server"; GCTL compose --host studio --allow-prod -- stop server; }
  n=$(PG postgres -c "select count(*) from pg_stat_activity where datid in ($B,$G) and backend_type='client backend' and pid<>pg_backend_pid()")
  say "11: client sessions on blue+green: $n (the rename ends any that remain)"
}
# ---- 12: the rename (one transaction), then STACK to P
s12() {
  if [ "$(db_name "$G")" != gbrain ] || [ "$(db_open "$G")" != true ]; then
    # both databases must be fenced before green may become `gbrain` (steps 3 and 10)
    for o in "$B" "$G"; do
      n=$(db_name "$o"); [ "$(db_open "$o")" = true ] || continue
      f=$(fence_state "$n"); case $f in *"|0|"*"|t") ;; *) die "12: database $n (oid $o) is not fenced ($f)";; esac
    done
    read -r sv _ < <(svc_state server); [ "$sv" != running ] || die "12: the server runs (step 11 first)"
    rename_to gbrain_v048 false gbrain true || die "12: rename did not complete (state above); re-run cutover.sh"
    wset RENAME_LSN "$(PG postgres -c 'select pg_current_wal_lsn()')"
  else say "12: rename already done (green oid $G is gbrain, open)"; fi
  [ -n "$(wget_ RENAME_LSN)" ] || wset RENAME_LSN "$(PG postgres -c 'select pg_current_wal_lsn()')"
  [ "$(PG gbrain -c "select value from config where key='version'")" = 344 ] || die "12: gbrain is not schema 344"
  if [ "$(stack_sha)" != "$P" ]; then
    say "12: STACK $(stack_sha | cut -c1-12) -> P ${P:0:12}"; git -C "$STACK_ROOT" checkout -q --detach "$P"
  fi
  [ "$(stack_rev)" = "$M" ] || die "12: STACK at P but studio.toml pins $(stack_rev)"
  GCTL render --host studio
}
# ---- 13: NEW up, guarded (green + 344 + M), postgres untouched, still disarmed
s13() {
  local sv rv
  read -r sv rv < <(svc_state server)
  if [ "$sv" = running ] && [ "$rv" = "$M" ]; then say "13: server already runs M"; else up_guarded; fi
  [ "$(armed_get)" = disarmed ] || die "13: ARMED is present in the new cron"
}
# ---- 15: nas-fleet canonical checkout to P, repin, replay past RENAME_LSN, same OIDs, images M
wait_replay() {  # wait_replay <lsn> <timeout s>
  local t=0 r
  while :; do
    r=$(NASPG -c "select left(pg_is_in_recovery()::text,1)||' '||left((pg_last_wal_replay_lsn() >= '$1'::pg_lsn)::text,1)")
    [ "$r" = "t t" ] && { say "standby: in recovery, replayed past $1"; return 0; }
    [ "${r%% *}" = t ] || die "standby: not in recovery ($r)"
    t=$((t+5)); [ $t -le "$2" ] || die "standby: replay has not reached $1 after $2 s ($r): paused or broken replay"
    sleep 5
  done
}
oids_match() {
  local a b
  a=$(PG postgres -c "select string_agg(datname||'='||oid||':'||datallowconn, ',' order by datname) from pg_database where datname like 'gbrain%'")
  b=$(NASPG -c "select string_agg(datname||'='||oid||':'||datallowconn, ',' order by datname) from pg_database where datname like 'gbrain%'")
  say "databases studio: $a"; say "databases nas:    $b"
  [ "$a" = "$b" ] || die "standby databases differ from the Studio's"
}
s15() {
  local sha
  freeze_check_nas >/dev/null || die "15: the freeze is not held on nas-fleet"
  sha=$(nas_sha)
  if [ "$sha" != "$P" ]; then
    say "15: nas-fleet canonical $(echo "$sha" | cut -c1-12) -> P ${P:0:12} (from its build checkout's t85-pin)"
    NAS "git -C $NAS_ROOT fetch -q $NAS_NEXT_ROOT refs/heads/t85-pin && test \"\$(git -C $NAS_ROOT rev-parse FETCH_HEAD)\" = $P && git -C $NAS_ROOT checkout -q --detach $P"
  fi
  [ "$(nas_sha)" = "$P" ] || die "15: nas-fleet canonical is not at P"
  if [ "$(nas_svc server | cut -d' ' -f2)" != "$M" ] || [ "$(nas_svc cron | cut -d' ' -f2)" != "$M" ]; then
    NASCTL standby repin --host nas-fleet || die "15: standby repin failed"
  fi
  wait_replay "$(need RENAME_LSN)" "${REPLAY_TIMEOUT:-600}"
  oids_match
  for s in server cron; do read -r a r < <(nas_svc "$s"); say "15: nas $s $a revision=$r"; [ "$r" = "$M" ] || die "15: nas $s is not M"; [ "$a" != running ] || die "15: nas $s runs"; done
  NASCTL standby status --host nas-fleet || die "15: standby status not FRESH/ELIGIBLE"
  if [ -z "$T85_SIM" ]; then PG postgres -c "select 'slot', slot_name, active, wal_status from pg_replication_slots"; fi
}
for s in 11 12 13 15; do
  "s$s"; wset STEP "$s"
  [ "$s" = "$THROUGH" ] && break
  [ "$s" = 13 ] && [ "$THROUGH" = 15 ] && [ "$(wget_ STEP14)" != ok ] && die "step 14 (acceptance) is not recorded: run $0 --accepted once it passes"
done
wstate | tee -a "$W/window.log"
say "cutover: through step $THROUGH"
