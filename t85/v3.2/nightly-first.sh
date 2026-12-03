#!/usr/bin/env bash
# t85/v3.2/nightly-first.sh: RUNBOOK v3.2 step 18's first nightly, run while still DISARMED (card t_d6ce2b68, fix 4).
#   1 ARMED must be absent (so no tick can race the manual run: the read showed a concurrent lock-holder returns rc 0
#     with zero rows imported, which an operator reads as success)
#   2 `gbrainjob run nightly-sync` (run always executes, armed or not); rc 0 required
#   3 a FRESH ok receipt: /state/results/nightly-sync.json started at/after this run began, result=ok
#   4 reconcile by root and count: every file queued during the window (mtime after QUEUE_SINCE, the cron's stamp at
#     preflight) under every nightly root is a live page (nightly-reconcile.py); missing = 0 for every root
#   5 only then: touch ARMED (and print the stale check that should read 0)
# Any failure leaves the cron DISARMED and exits non-zero: fix forward, re-run this script.
. "$(dirname "$0")/w-lib.sh"
V32=$(cd "$(dirname "$0")" && pwd)
: "${BRAIN:=$HOME/gbrain/brain}"
SINCE=$(need QUEUE_SINCE)
[ "$(armed_get)" = disarmed ] || die "ARMED is present: disarm first (docker exec gbrain-cron-1 rm -f /state/ARMED)"
ROOTS=$(docker exec gbrain-cron-1 sh -c 'echo "${GBRAIN_NIGHTLY_ROOTS:-vault x-bookmarks personal entities topics media/by-channel media/collections media/non-video media/by-creator media/books}"')
EXTS=$(docker exec gbrain-cron-1 sh -c '. /opt/gbrain-cron/lib/import-exts.sh; echo "$GBRAIN_IMPORT_EXTS"')
START=$(date +%s)
say "18: first nightly, disarmed: gbrainjob run nightly-sync (queue since $SINCE, roots: $ROOTS)"
rc=0; docker exec gbrain-cron-1 gbrainjob run nightly-sync || rc=$?
[ $rc = 0 ] || die "18: gbrainjob run nightly-sync rc=$rc (cron stays disarmed)"
docker exec gbrain-cron-1 cat /state/results/nightly-sync.json >"$W/nightly-first.json"
python3 - "$W/nightly-first.json" "$START" <<'PY' || die "18: no fresh ok receipt (cron stays disarmed)"
import json, sys, datetime
r = json.load(open(sys.argv[1])); start = float(sys.argv[2])
st = datetime.datetime.strptime(r["started"], "%Y-%m-%dT%H:%M:%S%z").timestamp()
print(f"receipt job={r.get('job')} result={r.get('result')} rc={r.get('rc')} started={r.get('started')} ended={r.get('ended')} effect={r.get('effect')} revision={str(r.get('revision'))[:12]}")
sys.exit(0 if (r.get("result") == "ok" and st >= start - 2 and r.get("ended")) else 1)
PY
python3 "$V32/nightly-reconcile.py" --brain "$BRAIN" --roots "$ROOTS" --since "$SINCE" --nightly-start "$START" \
  --exts "$EXTS" --psql "docker exec -i $PGC psql -X -At -v ON_ERROR_STOP=1 -U gbrain -d gbrain" | tee -a "$W/window.log" \
  || die "18: queued files are not all pages (cron stays disarmed)"
armed_set armed; say "18: ARMED ($(armed_get))"
wset NIGHTLY_FIRST ok
