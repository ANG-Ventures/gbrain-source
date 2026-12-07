#!/bin/bash
# jobs/upkeep.sh: run gbrain's free unattended upkeep when it is due (card t_83265297).
# Upstream runs upkeep from `gbrain serve` only on an idle tick with no POST /mcp since the last one
# (src/core/maintenance/idle.ts armIdleUpkeep; the HTTP serve's tick is 10 min). Our serve answers the agents'
# per-turn recall (the mem0 plugin's gbrain document lane in the Studio gateway) about every 20 s, so that window
# never comes: maintenance.last_run stood at 2026-12-05T10:45Z for 43 h with its round unfinished.
# Upstream's answer for a brain without an idle serve is an OS schedule of `gbrain maintain --unattended --runner
# schedule` (src/commands/maintain-schedule.ts), but runner `schedule` exits at once while a serve owns the brain, so
# this job names its runner `cron`. Same runner core, same record (maintenance.last_run), same leases: the serve's
# idle run and this one share the gbrain-cycle lease, so one of them skips (cycle_already_running).
# Never beside the nightly import: the crontab has no tick 03:00-04:59 and the job timeout (gbrainjob JOBS, 85 min)
# kills a 02:00 run by 03:26; if nightly-sync is running here anyway (a hand run) this run skips.
# What upkeep runs: lint, backlinks, extract, facts index, orphans, consolidate, bookkeeping GC (free); with an
# embedding key the embedding backlog under maintenance.embed_daily_usd (default $1 a day, the only metered step).
# Never purges a page, never calls a chat model.
# Exit 0: ran, not due, or skipped. Exit 1: a step failed, the CLI gave no outcome, or the upkeep record is older
# than STALE_H (upkeep is not happening whatever each tick says); gbrainjob records it and the host watch pages.
# A skip carries no record, so it is graded on the persisted one (gbrain maintain --status); unreadable = exit 1.
set -uo pipefail
ST="${GBRAIN_STATE_DIR:-/state}"
GBRAIN_BIN="${GBRAIN_BIN:-/usr/local/bin/gbrain}"
LOG="$ST/upkeep.log"
STALE_H="${GBRAIN_UPKEEP_STALE_H:-30}"

# gbrainjob holds $ST/locks/<job>.lock (flock) for a job's whole run: busy = nightly-sync is running now.
mkdir -p "$ST/locks"
lrc=0
python3 -c 'import fcntl, sys
f = open(sys.argv[1], "a")
try:
    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(75)' "$ST/locks/nightly-sync.lock" || lrc=$?
OUT="$ST/.upkeep-out.json"
rc=0
if [ "$lrc" = 75 ]; then
  # A skip still checks the persisted record below: an exit 0 here would write an ok receipt over an overdue or
  # failed upkeep record (Prism 38f15d925ee1, round 2).
  echo '{"status": "skipped", "code": "nightly_sync_running", "message": "gbrain upkeep skipped: nightly-sync is running (nightly-sync.lock held)"}' >"$OUT"
elif [ "$lrc" != 0 ]; then
  echo "gbrain upkeep: could not check the nightly-sync lock (rc=$lrc)"
  exit 1
else
  "$GBRAIN_BIN" maintain --unattended --runner cron --json >"$OUT" 2>>"$LOG" || rc=$?
fi

prc=0
python3 - "$OUT" "$rc" "$STALE_H" "$GBRAIN_BIN" "$LOG" <<'PY' || prc=$?
import datetime, json, subprocess, sys
path, rc, stale_h, gbrain, log = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), sys.argv[4], sys.argv[5]
try:
    text = open(path).read()
    o = json.loads(text[text.index("{"):])
except (OSError, ValueError) as e:
    print(f"gbrain upkeep: no JSON outcome from `gbrain maintain --unattended` (rc={rc}): {e}")
    print("EFFECT " + json.dumps({"status": "error", "rc": rc}))
    sys.exit(1)
r = o.get("record") or {}
if not r and o.get("status") == "skipped":
    # Operational skips (write_capacity_backpressure, cycle_already_running, nightly_sync_running, ...) carry no
    # record. Read the persisted one so a skip is graded on freshness and failed steps like any other tick; a skip
    # that cannot be checked fails rather than writing an ok receipt.
    try:
        with open(log, "a") as err:
            st = subprocess.run([gbrain, "maintain", "--status", "--json"], stdout=subprocess.PIPE, stderr=err,
                                text=True, timeout=300)
        s = json.loads(st.stdout[st.stdout.index("{"):])
        if st.returncode != 0 or "state" not in s:     # an error body ({"error": ...}) is not a status
            raise ValueError(f"maintain --status rc={st.returncode}: {s.get('code') or s.get('error') or 'no state'}")
    except (OSError, ValueError, subprocess.SubprocessError) as e:
        print(o.get("message", ""))
        print(f"gbrain upkeep: skipped ({o.get('code')}) and could not read the upkeep record: {e}")
        print("EFFECT " + json.dumps({"status": "skipped", "code": o.get("code"), "unchecked": True}))
        sys.exit(1)
    if not s.get("last_run"):
        # last_run null = never ran, or a record the CLI could not read: a skip proves nothing either way (Prism
        # 38f15d925ee1, round 3), so it fails as unchecked rather than writing an ok receipt.
        print(o.get("message", ""))
        print(f"gbrain upkeep: skipped ({o.get('code')}) and maintain --status has no last_run (state={s.get('state')})")
        print("EFFECT " + json.dumps({"status": "skipped", "code": o.get("code"), "unchecked": True,
                                      "state": s.get("state")}))
        sys.exit(1)
    r = {"at": s["last_run"], "runner": s.get("runner"), "steps": s.get("steps") or [],
         "next_due_at": s.get("next_due_at")}
steps = r.get("steps") or []
eff = {"status": o.get("status"), "code": o.get("code"), "last_run_at": r.get("at"), "runner": r.get("runner"),
       "record_status": r.get("status"), "round_open": (r.get("cursor") is not None) if "cursor" in r else None,
       "next_due_at": r.get("next_due_at"), "steps": len(steps),
       "steps_failed": sum(1 for s in steps if s.get("status") == "fail")}
# A round with a failed step stays failed on every tick until a later round replaces the record: a not_due tick
# re-reads that record, and exiting 0 there would write an ok receipt over the failure before the watch reads it.
# failed_round_at (the record's own `at`) is the watch's episode key, so the same failed round pages once.
failed_round = eff["steps_failed"] > 0
if failed_round:
    eff["failed_round_at"] = r.get("at")
print(o.get("message", ""))
for s in steps:
    if s.get("status") in ("fail", "warn"):
        print(f"  {s.get('status')}: {s.get('name')} ({s.get('scope')}) {s.get('code') or s.get('reason') or ''}")
stale = False
if r.get("at"):
    age_h = (datetime.datetime.now(datetime.timezone.utc)
             - datetime.datetime.fromisoformat(r["at"].replace("Z", "+00:00"))).total_seconds() / 3600
    eff["last_run_age_h"] = round(age_h, 1)
    stale = age_h > stale_h
print("EFFECT " + json.dumps({k: v for k, v in eff.items() if v is not None}, sort_keys=True))
if stale:
    print(f"gbrain upkeep: maintenance.last_run is {eff['last_run_age_h']} h old (> {stale_h:g} h): upkeep is not running")
    sys.exit(1)
if failed_round:
    print(f"gbrain upkeep: the round recorded at {r.get('at')} has {eff['steps_failed']} failed step(s)")
    sys.exit(1)
PY
rm -f "$OUT"
[ "$rc" = 0 ] && rc=$prc
exit "$rc"
