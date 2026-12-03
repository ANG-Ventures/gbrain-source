#!/bin/bash
# t85/v3.2/r-rollback.sh (rehearsal, ace-media): cutover.sh and rollback.sh, state-aware, once from EACH rollback point
# (after 11, 12, 13, 14, 15), plus the rename interrupted at every statement (forward and back), the two half-done
# states an older recipe could leave, the `up` schema gate, and a paused standby caught by step 15.
# REAL: postgres (blue = the pre-upgrade dump restored, 50,960 pages, schema 147; green = the v0.60 fixture, 344),
# a REAL physical standby of it (pg_basebackup, streaming, on :5433 in the same namespace), the fence, the renames,
# WAL/LSN, the git checkouts (STACK and nas-fleet canonical/build, with hosts/*.toml pins), the swap freeze (real flock).
# SIMULATED (t85/v3.2/sim/gbrainctl, files under $SIM): compose containers on both hosts, ARMED, hermes cron state.
# Usage: r-rollback.sh [setup|points|all]
. "$(dirname "$0")/lib.sh"
set +e +o pipefail
V=$(cd "$(dirname "$0")" && pwd)
SIM=$D/sim; SB=$CARD-sb; SBP=5433
export T85_SIM=$SIM T85_DOCKER_SUDO=1 PGC=$PG W=$D/w-cut STACK_ROOT=$SIM/studio-root NAS_ROOT=$SIM/nas/root NAS_NEXT_ROOT=$SIM/nas/next
export GBRAIN_SWAP_STATE=$SIM/studio/swap-state FUSED_FILES="$SIM/rail_render.py $SIM/grounding.sh" REPLAY_TIMEOUT=300
OLD_REV=7969d9685cfb37a2d7c695a6a94d4d4aaa4f4ae7; M=1e104270aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa   # M: a rehearsal stand-in
step() { printf '\n%s ===== %s\n' "$(date -Is)" "$*"; }
PF="bash $V/preflight.sh"; CUT="bash $V/cutover.sh"; RB="bash $V/rollback.sh"
dbs() { q postgres -c "select string_agg(oid||':'||datname||':'||datallowconn, ' ' order by oid) from pg_database where datname like 'gbrain%'"; }

setup() {
  step "setup: sim dirs, git checkouts (STACK, nas canonical, nas build), standby"
  DK run --rm -v "$D":/d --entrypoint rm "$PGIMG" -rf /d/sim /d/w-cut /d/sbdata
  mkdir -p "$SIM"/{studio,nas,vcron,bin} "$W"; cp "$V/sim/gbrainctl" "$SIM/bin/"
  g=$SIM/studio-root; mkdir -p "$g/deploy/stack/hosts"; git -C "$g" init -q; git -C "$g" config user.email r@t85; git -C "$g" config user.name t85
  pin() { for h in studio nas-fleet; do printf 'name = "%s"\nrevision = "%s"\n' "$h" "$1" >"$g/deploy/stack/hosts/$h.toml"; done; }
  pin "$OLD_REV"; echo sim >"$g/deploy/stack/gbrainctl"; git -C "$g" add -A; git -C "$g" commit -qm OLD; OLD_SHA=$(git -C "$g" rev-parse HEAD)
  pin "$M"; git -C "$g" commit -qam P; P_SHA=$(git -C "$g" rev-parse HEAD); git -C "$g" checkout -q --detach "$OLD_SHA"
  git clone -q "$g" "$SIM/nas/root"; git -C "$SIM/nas/root" checkout -q --detach "$OLD_SHA"
  git clone -q "$g" "$SIM/nas/next"; git -C "$SIM/nas/next" checkout -q -B t85-pin "$P_SHA"
  echo "OLD_SHA=$OLD_SHA P_SHA=$P_SHA" >"$SIM/shas"
  for s in server cron; do echo "running $OLD_REV" >"$SIM/studio/$s"; echo "created $OLD_REV" >"$SIM/nas/$s"; done
  touch "$SIM/studio/ARMED"; echo scheduled >"$SIM/vcron/70c54de14efe"; echo paused >"$SIM/vcron/dd1e1edb0001"   # one of each: restore must be exact
  printf "x = r.get('fused_score', r.get('score', 0))\n" >"$SIM/rail_render.py"; printf 'score = ch.get("fused_score", ch.get("score", ""))\n' >"$SIM/grounding.sh"
  # the standby: a real physical replica of the rehearsal cluster (blue's 24 GB included), streaming on :5433
  DK rm -f "$SB" >/dev/null 2>&1; sleep 2
  q postgres -c "select pg_drop_replication_slot(slot_name) from pg_replication_slots where slot_name='t85_v32_standby'" >/dev/null
  mkdir -p "$D/sbdata"; chmod 777 "$D/sbdata"; t0
  DK run -d --name "$SB" --network "container:$PG" -u postgres -v "$D/sbdata":/var/lib/postgresql/data --entrypoint sh "$PGIMG" -c \
    "pg_basebackup --checkpoint=fast -h 127.0.0.1 -p 5432 -U gbrain -D /var/lib/postgresql/data/s -X stream -R -C -S t85_v32_standby && chmod 700 /var/lib/postgresql/data/s && exec postgres -D /var/lib/postgresql/data/s -p $SBP -c shared_buffers=256MB" >/dev/null
  for _ in $(seq 600); do DK exec "$SB" pg_isready -q -h 127.0.0.1 -p $SBP -U gbrain -d postgres 2>/dev/null && break; sleep 2; done
  t1 standby_basebackup
  echo "$SB" >"$SIM/standby-container"; echo $SBP >"$SIM/standby-port"
  echo "standby in_recovery=$(DK exec "$SB" psql -X -At -U gbrain -p $SBP -d postgres -c 'select pg_is_in_recovery()')"
  echo "primary sees: $(q postgres -c "select application_name||' '||state||' '||sync_state from pg_stat_replication")"
}

prep_window() {  # the state the window has reached by step 10, from wherever the last round left it
  # crons paused (step 1), importers stopped and disarmed (step 2), blue fenced (3), green open and fenced (10)
  for j in 70c54de14efe dd1e1edb0001; do echo paused >"$SIM/vcron/$j"; done
  rm -f "$SIM/studio/ARMED"; read -r a r <"$SIM/studio/cron"; echo "exited $r" >"$SIM/studio/cron"
  q postgres -c "alter database gbrain_v060 with allow_connections true" >/dev/null
  if [ "$(q gbrain -c "select count(*) from pg_proc where proname='t85_fence_status'")" = 0 ]; then q gbrain -f /dev/stdin <"$V/50-fence.sql" >/dev/null; fi
  q gbrain -c "select 'blue_fence_on', t85_fence_on('$CARD')" >/dev/null 2>&1 || true
  if [ "$(q gbrain_v060 -c "select count(*) from pg_proc where proname='t85_fence_status'")" = 0 ]; then q gbrain_v060 -f /dev/stdin <"$V/50-fence.sql" >/dev/null; fi
  q gbrain_v060 -c "select t85_fence_on('$CARD')" >/dev/null 2>&1 || true
  $PF freeze 2>&1 | grep -E 'FREEZE|freeze|REFUSED'
  echo "STEP14=reset" >>"$W/state.env"
  echo "prep: blue fence $(q gbrain -c 'select * from t85_fence_status()') green fence $(q gbrain_v060 -c 'select * from t85_fence_status()') dbs $(dbs)"
}

verify_rolled_back() {  # every readback rollback.sh promises, independently of its own output
  local ok=1 x
  . "$SIM/shas"
  x=$(q postgres -c "select datname||':'||datallowconn from pg_database where oid=$(grep '^BLUE_OID=' "$W/state.env" | tail -1 | cut -d= -f2)"); [ "$x" = gbrain:true ] || { echo "  FAIL blue $x"; ok=0; }
  x=$(q postgres -c "select datname||':'||datallowconn from pg_database where oid=$(grep '^GREEN_OID=' "$W/state.env" | tail -1 | cut -d= -f2)"); [ "$x" = gbrain_v060:false ] || { echo "  FAIL green $x"; ok=0; }
  x=$(q gbrain -c "select value from config where key='version'"); [ "$x" = 147 ] || { echo "  FAIL version $x"; ok=0; }
  x=$(q gbrain -c "select count(*)||' '||md5(string_agg(source_id||'/'||slug||':'||coalesce(content_hash,''),',' order by source_id,slug)) from pages where deleted_at is null"); [ "$x" = "$(grep '^BLUE_FP=' "$W/state.env" | tail -1 | cut -d= -f2)" ] || { echo "  FAIL fp $x"; ok=0; }
  x=$(q gbrain -c "select count(*) from pg_proc where proname like 't85_fence%'")$(q gbrain -c "select count(*) from pg_trigger where tgname like 't85_%'"); [ "$x" = 00 ] || { echo "  FAIL fence objects $x"; ok=0; }
  [ "$(git -C "$STACK_ROOT" rev-parse HEAD)" = "$OLD_SHA" ] || { echo "  FAIL STACK"; ok=0; }
  [ "$(git -C "$NAS_ROOT" rev-parse HEAD)" = "$OLD_SHA" ] || { echo "  FAIL nas canonical"; ok=0; }
  [ "$(cat "$SIM/studio/server") $(cat "$SIM/studio/cron")" = "running $OLD_REV running $OLD_REV" ] || { echo "  FAIL studio containers $(cat "$SIM/studio/server") / $(cat "$SIM/studio/cron")"; ok=0; }
  [ "$(cat "$SIM/nas/server" | cut -d' ' -f2)$(cat "$SIM/nas/cron" | cut -d' ' -f2)" = "$OLD_REV$OLD_REV" ] || { echo "  FAIL nas containers"; ok=0; }
  [ -e "$SIM/studio/ARMED" ] || { echo "  FAIL ARMED not restored"; ok=0; }
  [ "$(cat "$SIM/vcron/70c54de14efe") $(cat "$SIM/vcron/dd1e1edb0001")" = "scheduled paused" ] || { echo "  FAIL vcrons $(cat "$SIM/vcron/70c54de14efe") $(cat "$SIM/vcron/dd1e1edb0001")"; ok=0; }
  x=$(DK exec "$SB" psql -X -At -U gbrain -p $SBP -d postgres -c "select left(pg_is_in_recovery()::text,1)||' '||left((pg_last_wal_replay_lsn() >= '$(grep '^ROLLBACK_LSN=' "$W/state.env" | tail -1 | cut -d= -f2)'::pg_lsn)::text,1)"); [ "$x" = "t t" ] || { echo "  FAIL standby $x"; ok=0; }
  python3 "$V/swap-freeze.py" check >/dev/null && { echo "  FAIL studio freeze still held"; ok=0; }
  GBRAIN_SWAP_STATE=$SIM/nas/swap-state python3 "$V/swap-freeze.py" check >/dev/null && { echo "  FAIL nas freeze still held"; ok=0; }
  echo "VERIFY rolled_back=$([ $ok = 1 ] && echo PASS || echo FAIL) dbs $(dbs) armed=$([ -e "$SIM/studio/ARMED" ] && echo armed) vcrons=$(cat "$SIM/vcron/70c54de14efe"),$(cat "$SIM/vcron/dd1e1edb0001") standby_past_rollback_lsn=$x"
}

receipts() {
  step "receipts: preflight check0b (and its block), record, freeze, bluefp, green"
  printf 'x = r.get("score", 0)\n' >"$SIM/rail_render.py.bad"; FUSED_FILES="$SIM/rail_render.py.bad $SIM/grounding.sh" $PF check0b; echo "check0b with a printer missing fused_score: rc=$?"
  $PF check0b; echo "check0b rc=$?"
  . "$SIM/shas"; $PF record "$M" "$P_SHA" 2>&1 | grep -E 'receipt|REFUSED'
  prep_window
  $PF bluefp 2>&1 | grep -E 'receipt|REFUSED'; $PF green 2>&1 | grep -E 'receipt|REFUSED'
}

round() {  # round <point>: cut over to <point>, roll back, verify
  local p=$1
  step "ROLLBACK POINT: after step $p"
  prep_window
  case $p in
    11|12|13) $CUT --through "$p" 2>&1 | grep -E ' (11|12|13|15):|rename:|up:|REFUSED|cutover:' ;;
    14) $CUT --through 13 2>&1 | grep -E ' (13):|up:|REFUSED|cutover:'; echo "(step 14 acceptance: the operator's; recorded)"; $CUT --accepted 2>&1 | grep receipt ;;
    15) $CUT --through 13 2>&1 | grep -E 'REFUSED|cutover:'; $CUT --through 15 2>&1 | grep -E 'REFUSED'; echo "(--through 15 without --accepted: refused above)"
        $CUT --accepted >/dev/null 2>&1; $CUT --through 15 2>&1 | grep -E ' 15:|standby|databases|REFUSED|cutover:|REPIN' ;;
  esac
  echo "state at the rollback point: dbs $(dbs) studio $(cat "$SIM/studio/server") nas_sha $(git -C "$NAS_ROOT" rev-parse --short HEAD) nas $(cat "$SIM/nas/server") stack $(git -C "$STACK_ROOT" rev-parse --short HEAD)"
  $RB 2>&1 | grep -E 'R1|rename:|up:|REFUSED|FREEZE' | sed 's/^/  /'
  verify_rolled_back
}

points() {
  receipts
  round 11
  step "the rename interrupted at EVERY statement (forward, inside cutover step 12), then finished by a re-run"
  prep_window; $CUT --through 11 >/dev/null 2>&1
  for k in 1 2 3 4 5 6 7 8; do
    T85_INTERRUPT_AT=$k $CUT --through 12 >/dev/null 2>&1; echo "interrupt after statement $k: rc=$? dbs $(dbs) ($(grep -c . "$W/last-rename.sql") statements; $(tail -1 "$W/window.log" | cut -c27-))"
  done
  echo "--- the rollback's own rename interrupted at every statement, then finished by a re-run"
  for k in 1 2 3 4 5 6 7 8; do
    T85_INTERRUPT_AT=$k $RB >/dev/null 2>&1; echo "rollback interrupt after statement $k: rc=$? dbs $(dbs)"
  done
  $RB 2>&1 | grep -E 'R1.7: standby|REFUSED'; verify_rolled_back
  echo "--- half-done state an OLDER recipe leaves (v3.1 80-rename.sh, separate commits): stopped after the closes"
  prep_window; $CUT --through 11 >/dev/null 2>&1
  q postgres -c "alter database gbrain with allow_connections false" -c "alter database gbrain_v060 with allow_connections false"; echo "both closed: dbs $(dbs)"
  $CUT --through 12 2>&1 | grep -E 'rename:|REFUSED'; echo "re-run: dbs $(dbs) stack $(git -C "$STACK_ROOT" rev-parse --short HEAD)"
  $RB 2>&1 | grep -E 'REFUSED'; verify_rolled_back
  echo "--- half-done: renamed but both still closed (stopped before the reopen)"
  prep_window; $CUT --through 11 >/dev/null 2>&1
  q postgres -c "alter database gbrain with allow_connections false" -c "alter database gbrain_v060 with allow_connections false" \
    -c "begin" -c "alter database gbrain rename to gbrain_v048" -c "alter database gbrain_v060 rename to gbrain" -c "commit"; echo "renamed, both closed: dbs $(dbs)"
  $CUT --through 12 2>&1 | grep -E 'rename:|REFUSED'; echo "re-run: dbs $(dbs)"
  $RB 2>&1 | grep -E 'REFUSED' ; verify_rolled_back
  round 12
  round 13
  step "the up gate: STACK at P (M) while gbrain is blue (147) -> refused; STACK at OLD while gbrain is green -> refused"
  prep_window; . "$SIM/shas"
  git -C "$STACK_ROOT" checkout -q --detach "$P_SHA"; bash -c ". $V/w-lib.sh; up_guarded" 2>&1 | grep -E 'REFUSED|up:'; git -C "$STACK_ROOT" checkout -q --detach "$OLD_SHA"
  $CUT --through 12 >/dev/null 2>&1; git -C "$STACK_ROOT" checkout -q --detach "$OLD_SHA"; bash -c ". $V/w-lib.sh; up_guarded" 2>&1 | grep -E 'REFUSED|up:'
  echo "studio containers unchanged by the refusals: $(cat "$SIM/studio/server") / $(cat "$SIM/studio/cron")"
  $RB 2>&1 | grep -E 'REFUSED'; verify_rolled_back
  round 14
  step "step 15 catches a paused standby (replay paused before the rename; REPLAY_TIMEOUT=20)"
  prep_window; DK exec "$SB" psql -X -At -U gbrain -p $SBP -d postgres -c "select pg_wal_replay_pause()" >/dev/null
  $CUT --through 13 >/dev/null 2>&1; $CUT --accepted >/dev/null 2>&1; REPLAY_TIMEOUT=20 $CUT --through 15 2>&1 | grep -E 'REFUSED|standby'
  DK exec "$SB" psql -X -At -U gbrain -p $SBP -d postgres -c "select pg_wal_replay_resume()" >/dev/null; echo "replay resumed"
  $RB 2>&1 | grep -E 'REFUSED'; verify_rolled_back
  round 15
  step "after the lift: rollback refuses (cut over to 15, lift green's fence, run rollback)"
  prep_window; $CUT --through 13 >/dev/null 2>&1; $CUT --accepted >/dev/null 2>&1; $CUT --through 15 >/dev/null 2>&1
  q gbrain -c "select 'lift', t85_fence_off()"; $RB 2>&1 | grep -E 'REFUSED'
  echo "LIFT=$(date -Is)" >>"$W/state.env"; $RB 2>&1 | grep -E 'REFUSED'; $CUT --through 15 2>&1 | grep -E 'REFUSED'
  echo "(rehearsal only, to leave the cluster as found: re-fence green, drop the LIFT line, roll back)"
  q gbrain -c "select t85_fence_on('$CARD')" >/dev/null; sed -i '/^LIFT=/d' "$W/state.env"; $RB 2>&1 | grep -E 'REFUSED'; verify_rolled_back
}

case ${1:-all} in
setup) setup ;;
points) points ;;
all) setup; points ;;
esac
