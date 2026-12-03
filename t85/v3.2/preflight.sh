#!/usr/bin/env bash
# t85/v3.2/preflight.sh: the window's preflight and receipts (card t_d6ce2b68, fixes 3 and 5).
#   preflight.sh check0b             step 0b: both score printers use fused_score, else the window is BLOCKED (rc 2)
#   preflight.sh record <M> <P>      step 0g (before step 1): what rollback must restore, read now and written to the
#                                    receipt: OLD_SHA / OLD_REV (STACK), M, P (P's studio.toml pins M), NAS_OLD_SHA and
#                                    nas-fleet's build checkout at P (refs/heads/t85-pin), BLUE_OID, each hermes
#                                    cron's state (scheduled or paused), ARMED, the cron's last-nightly stamp (QUEUE_SINCE)
#   preflight.sh freeze              step 1: hold the swap lock on the Studio AND nas-fleet until step 18
#   preflight.sh bluefp              step 4: BLUE_FP (fenced blue's page fingerprint) into the receipt
#   preflight.sh green               step 5: GREEN_OID (the restored gbrain_v060) into the receipt
#   preflight.sh release             step 18 / end of rollback: release the freeze on both hosts
#   preflight.sh state               print the state every window script reads first
. "$(dirname "$0")/w-lib.sh"
V32=$(cd "$(dirname "$0")" && pwd)
: "${FUSED_FILES:=$HOME/gbrain/rail_render.py $HOME/.hermes/scripts/grounding.sh}"
case ${1:-} in
check0b)
  bad=0
  for f in $FUSED_FILES; do
    n=$(grep -c fused_score "$f" 2>/dev/null || true); n=${n:-0}
    echo "0b $f fused_score_lines=$n"; [ "$n" -ge 1 ] || bad=1
  done
  if [ $bad = 1 ]; then say "BLOCKED: step 0b is not satisfied (a score printer does not read fused_score): the window does not start"; exit 2; fi
  wset STEP0B ok ;;
record)
  M=${2:?usage: record <M> <P>}; P=${3:?usage: record <M> <P>}
  [ "$(wget_ STEP0B)" = ok ] || die "run check0b first (step 0b gates the window)"
  [ -z "$(wget_ OLD_SHA)" ] || die "the receipt already holds OLD_SHA=$(wget_ OLD_SHA): one window, one record"
  [ "$(svc_state server | cut -d' ' -f1)" = running ] || die "blue's server is not running: record before the window"
  git -C "$STACK_ROOT" cat-file -e "$P^{commit}" 2>/dev/null || die "P $P is not in $STACK_ROOT (git fetch first)"
  pm=$(git -C "$STACK_ROOT" show "$P:deploy/stack/hosts/studio.toml" | sed -n 's/^revision *= *"\(.*\)".*/\1/p')
  [ "$pm" = "$M" ] || die "P's hosts/studio.toml pins $pm, not M=$M"
  pn=$(git -C "$STACK_ROOT" show "$P:deploy/stack/hosts/nas-fleet.toml" | sed -n 's/^revision *= *"\(.*\)".*/\1/p')
  [ "$pn" = "$M" ] || die "P's hosts/nas-fleet.toml pins $pn, not M=$M"
  ns=$(NAS "git -C $NAS_NEXT_ROOT rev-parse refs/heads/t85-pin" 2>/dev/null || true)
  [ "$ns" = "$P" ] || die "nas-fleet build checkout $NAS_NEXT_ROOT has no refs/heads/t85-pin = P (step 0c)"
  B=$(PG postgres -c "select oid from pg_database where datname='gbrain'")
  [ "$(PG gbrain -c "select value from config where key='version'")" = 147 ] || die "gbrain is not schema 147"
  wset OLD_SHA "$(stack_sha)"; wset OLD_REV "$(stack_rev)"; wset M "$M"; wset P "$P"
  wset NAS_OLD_SHA "$(nas_sha)"; wset BLUE_OID "$B"; wset ARMED_PRE "$(armed_get)"
  for j in $VCRONS; do wset "VCRON_$j" "$(vcron_get "$j")"; done
  if [ -z "$T85_SIM" ]; then
    q=$(docker exec gbrain-cron-1 sh -c 'stat -c %Y /state/last-nightly-sync 2>/dev/null || echo 0'); wset QUEUE_SINCE "$q"
  fi
  wstate ;;
freeze)
  python3 "$V32/swap-freeze.py" hold --reason "$CARD window"
  if [ -n "$T85_SIM" ]; then GBRAIN_SWAP_STATE="$T85_SIM/nas/swap-state" python3 "$V32/swap-freeze.py" hold --reason "$CARD window"
  else scp -q "$V32/swap-freeze.py" "$NAS_SSH:gbrain-upgrade-v32/swap-freeze.py" 2>/dev/null || { ssh -o BatchMode=yes "$NAS_SSH" 'mkdir -p ~/gbrain-upgrade-v32' && scp -q "$V32/swap-freeze.py" "$NAS_SSH:gbrain-upgrade-v32/swap-freeze.py"; }
       ssh -o BatchMode=yes "$NAS_SSH" "python3 ~/gbrain-upgrade-v32/swap-freeze.py hold --reason '$CARD window'"; fi
  freeze_required && say "freeze held on both hosts" ;;
bluefp)   # step 4: the fingerprint of fenced blue (R1 and step 5 compare against it)
  [ "$(PG postgres -c "select oid from pg_database where datname='gbrain'")" = "$(need BLUE_OID)" ] || die "gbrain is not blue"
  wset BLUE_FP "$(fp_of gbrain)" ;;
green)
  G=$(PG postgres -c "select oid from pg_database where datname='gbrain_v060'")
  [ -n "$G" ] || die "no gbrain_v060"
  [ "$G" != "$(need BLUE_OID)" ] || die "gbrain_v060 has blue's OID"
  wset GREEN_OID "$G" ;;
release)
  python3 "$V32/swap-freeze.py" release
  if [ -n "$T85_SIM" ]; then GBRAIN_SWAP_STATE="$T85_SIM/nas/swap-state" python3 "$V32/swap-freeze.py" release
  else ssh -o BatchMode=yes "$NAS_SSH" 'python3 ~/gbrain-upgrade-v32/swap-freeze.py release'; fi ;;
state) wstate ;;
*) sed -n '2,12p' "$0"; exit 64 ;;
esac
