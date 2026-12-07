#!/bin/bash
# jobs/upkeep.sh: run gbrain's unattended upkeep when it is due (card t_83265297).
# Upstream runs upkeep from `gbrain serve` only on an idle tick with no POST /mcp since the last one
# (src/core/maintenance/idle.ts armIdleUpkeep; the HTTP serve's tick is 10 min). Our serve answers the agents'
# per-turn recall (the mem0 plugin's gbrain document lane in the Studio gateway) about every 20 s, so that window
# never comes: maintenance.last_run stood at 2026-12-05T10:45Z for 43 h with its round unfinished.
# Upstream's answer for a brain without an idle serve is an OS schedule of `gbrain maintain --unattended --runner
# schedule` (src/commands/maintain-schedule.ts), which exits at once while a serve owns the brain. Runner `cron` steps
# around that one owned-by-serve gate and nothing else: same runner core (src/core/maintenance/run.ts), same record
# (maintenance.last_run), same gbrain-cycle and per-source leases as the serve's idle run (one of them skips).
#
# What one round runs and may write (run.ts unattendedPlan + the phase table src/core/cycle/phase-table.ts at this head,
# on our keyed brain; soft deletes and page rewrites are real, nothing here is a dry run):
#   global item: unindexed_files (schedules unindexed committed files for the next sync: op_checkpoints rows),
#     resolve_symbol_edges (code-edge metadata on chunks), orphans (read-only report), bookkeeping_gc (DELETES
#     bookkeeping rows and files past retention: checkpoints, receipts, audit files; never a page).
#   per source: lint (repairs pages through the maintenance coordinator), backlinks (audit only), sync (imports the
#     source checkout: page writes, renames and soft deletes), extract (link and timeline rows), extract_facts (facts
#     rows; their embedding waits for the embed step), recompute_emotional_weight (a derived column on pages),
#     consolidate (consolidated takes, facts AND pages), schema-suggest (suggestion rows). lint, backlinks and sync
#     need the source's local_path; this job refuses to run while any live source has one (preflight below).
#   transcript_archive (while `gbrain transcripts archive` is on, as here): conversation pages from the harness
#     session stores this container can read (none are mounted; on the scratch stack it created the `conversations`
#     source row and no page).
#   embed (keyed brain): the one metered step, under maintenance.embed_daily_usd per UTC day (run.ts
#     embedWithinDailyCap). This job sets that key to GBRAIN_UPKEEP_EMBED_DAILY_USD (site value
#     upkeep_embed_daily_usd, default 0 = the step skips with embed_cap_off and calls nothing) before anything runs,
#     and refuses by name when it cannot. The cap is admitted by estimate: a budget, not a ceiling.
#   held on a keyed brain: fence_repair, content_repair. Never: the page purge, a chat-model phase, a paid phase.
#
# Locks: gbrainjob holds the shared brain-write lock for the whole run (JOBS brain_lock_wait 0): when the nightly
# import holds it, gbrainjob runs this script with GBRAINJOB_BRAIN_LOCK_BUSY set and it runs nothing, only grades.
#
# Green (exit 0) only when the last round CLOSED within STALE_H hours and nothing in the record is failing. Every
# tick, whatever it did, grades: the last closed round (the record's `at` when its cursor is null and it is ok; else
# $ST/upkeep-closed-at, which this job writes only when it sees a closed ok round), an open round older than STALE_H,
# failed steps, a step in back-off or at UPKEEP_BACKOFF_FAILURES consecutive failures, and `maintain --status`
# (failing, overdue, off, or unreadable). Each fault has a key constant for the fault's life; EFFECT `faults` lists
# them, and gbrain-stack-watch pages once per key.
#
# Time: `maintain` gets the time gbrainjob left this run (GBRAINJOB_DEADLINE, epoch s) minus GRADE_S, then a TERM; that
# tick is graded like any other (outcome `out_of_time`, not a fault by itself, red only by the rules above).
# gbrainjob's own kill at the job timeout stays the backstop only. A TERM'd run writes no record (measured on a copy of
# the real brain: the cycle logs `aborted (SIGTERM)`, releases its lease, and the record does not move), so the next
# tick starts the remaining work again; a round that never fits one tick goes stale and pages. On that copy (53,093
# pages) a full round took 110-143 s, against a budget of about 4,500 s.
set -uo pipefail
ST="${GBRAIN_STATE_DIR:-/state}"
GBRAIN_BIN="${GBRAIN_BIN:-/usr/local/bin/gbrain}"
PSQL="${GBRAIN_PSQL:-psql}"
LOG="$ST/upkeep.log"
STALE_H="${GBRAIN_UPKEEP_STALE_H:-30}"
EMBED_USD="${GBRAIN_UPKEEP_EMBED_DAILY_USD:-0}"
GRADE_S="${GBRAIN_UPKEEP_GRADE_S:-600}"   # kept for grading: psql 120 s + status 300 s (the grader's timeouts) + slack
MIN_S="${GBRAIN_UPKEEP_MIN_S:-60}"        # less time left than this: do not start a round slice at all
OUT="$ST/.upkeep-out.json"
mkdir -p "$ST"
: >"$OUT"

status_json() { "$GBRAIN_BIN" maintain --status --json 2>>"$LOG"; }
refuse() {   # a refusal is graded like any tick; its code is the fault key
  printf '{"status": "refused", "code": "%s", "message": "gbrain upkeep refused: %s"}\n' "$1" "$2" >"$OUT"
}

# The embed cap the runtime reads (maintenance.embed_daily_usd, run.ts readEmbedDailyCapUsd) as `maintain --status`
# reports it (null on a keyless brain): exit 0 equal (or keyless), 3 different, other = no status.
cap_ok() { status_json | python3 -c 'import json, sys
t = sys.stdin.read()
s = json.loads(t[t.index("{"):])
if "state" not in s:          # an error body ({"error": ...}) is not a status
    sys.exit(4)
c = s.get("embed_daily_cap_usd")
sys.exit(0 if c is None or float(c) == float(sys.argv[1]) else 3)' "$EMBED_USD" 2>>"$LOG"; }

# Everything that must hold before a round may write; a failure writes a refusal into $OUT and runs nothing.
preflight() {
  # A source with a local_path gets the per-source sync, lint and backlinks: sync imports that checkout on its own
  # slug scheme (measured on a scratch stack: local_path = the brain repo added 16 duplicate pages, notes/note-1 beside
  # the nightly import's note-1) and may soft-delete. The nightly import writes none of that, so upkeep refuses by
  # name. Measured too: a missing local_path skips those phases (no_brain_dir), and an empty dir (an unmounted mount
  # point) changed nothing. This brain's sources carry no local_path.
  local lp=0 local_ids crc=0
  local_ids=$("$PSQL" -XqtA -v ON_ERROR_STOP=1 -c \
    "select string_agg(id, ',' order by id) from sources where local_path is not null and not archived" 2>>"$LOG") || lp=$?
  [ "$lp" = 0 ] || { refuse sources_unchecked "could not read the sources table (psql rc=$lp, see $LOG)"; return 1; }
  [ -z "$local_ids" ] || { refuse source_has_local_path \
    "source(s) $local_ids have a local_path, so the round would sync them; the nightly import does not"; return 1; }
  python3 -c 'import sys; v = float(sys.argv[1]); sys.exit(0 if 0 <= v < float("inf") else 1)' "$EMBED_USD" 2>/dev/null \
    || { refuse embed_cap_invalid "GBRAIN_UPKEEP_EMBED_DAILY_USD=$EMBED_USD is not a dollar amount >= 0"; return 1; }
  cap_ok || crc=$?
  if [ "$crc" = 3 ]; then
    "$GBRAIN_BIN" config set maintenance.embed_daily_usd "$EMBED_USD" >>"$LOG" 2>&1 || true
    crc=0; cap_ok || crc=$?
  fi
  [ "$crc" != 3 ] || { refuse embed_cap_not_set "maintenance.embed_daily_usd does not read $EMBED_USD after config set (see $LOG)"; return 1; }
  [ "$crc" = 0 ] || { refuse embed_cap_unchecked "maintain --status did not answer (rc=$crc), so the embed cap is unchecked (see $LOG)"; return 1; }
}

rc=0
if [ -n "${GBRAINJOB_BRAIN_LOCK_BUSY:-}" ]; then
  printf '{"status": "skipped", "code": "brain_lock_busy", "message": "gbrain upkeep skipped: the brain-write lock is held (%s)"}\n' \
    "${GBRAINJOB_BRAIN_LOCK_BUSY//\"/}" >"$OUT"
elif preflight; then
  if [ -z "${GBRAINJOB_DEADLINE:-}" ]; then        # run by hand, outside gbrainjob: no budget
    "$GBRAIN_BIN" maintain --unattended --runner cron --json >"$OUT" 2>>"$LOG" || rc=$?
  else
    left=$(( GBRAINJOB_DEADLINE - $(date +%s) - GRADE_S ))
    if [ "$left" -lt "$MIN_S" ]; then
      rc=124
    else
      timeout -s TERM -k 60 "$left" "$GBRAIN_BIN" maintain --unattended --runner cron --json >"$OUT" 2>>"$LOG" || rc=$?
    fi
    if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then   # timeout's TERM (124) or its KILL after the grace (137)
      printf '{"status": "out_of_time", "code": "budget_exhausted", "message": "gbrain upkeep: out of time after a %s s budget; the next tick runs the round again"}\n' \
        "$left" >"$OUT"
      rc=0
    fi
  fi
fi

prc=0
python3 - "$OUT" "$rc" "$STALE_H" "$GBRAIN_BIN" "$LOG" "$PSQL" "$ST/upkeep-closed-at" <<'PY' || prc=$?
import datetime, json, os, subprocess, sys
path, rc, stale_h, gbrain, log, psql, closed_path = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), *sys.argv[4:]
BACKOFF_FAILURES = 3          # run.ts UPKEEP_BACKOFF_FAILURES
now = datetime.datetime.now(datetime.timezone.utc)
faults: dict[str, str] = {}   # class -> key, constant for the life of that fault


def ts(s):
    return datetime.datetime.fromisoformat(str(s).replace("Z", "+00:00"))


def age_h(s):
    return (now - ts(s)).total_seconds() / 3600


def first_json(text):
    return json.loads(text[text.index("{"):])


def unchecked(why):
    faults.setdefault("unchecked", f"unchecked:{why}")


try:
    o = first_json(open(path).read())
except (OSError, ValueError):
    o = None
    unchecked(f"no_outcome_rc{rc}")
o = o or {}
if o.get("status") == "refused":
    faults["refused"] = f"refused:{o.get('code')}"
elif o.get("status") == "ran" and not o.get("record"):     # run.ts: `Upkeep stopped` (an exception) carries no record
    faults["failed"] = f"failed:run/{o.get('code') or 'maintenance_failed'}"

r = o.get("record")
if not r:   # a skip, a refusal or a stopped run carries no record: read the persisted one
    try:
        q = subprocess.run([psql, "-XqtA", "-v", "ON_ERROR_STOP=1", "-c",
                            "select value from config where key = 'maintenance.last_run'"],
                           stdout=subprocess.PIPE, stderr=open(log, "a"), text=True, timeout=120)
        if q.returncode != 0:
            raise ValueError(f"psql rc={q.returncode}")
        r = json.loads(q.stdout) if q.stdout.strip() else None
    except (OSError, ValueError, subprocess.SubprocessError):
        r = None
        unchecked("record_unreadable")
try:
    with open(log, "a") as err:
        st = subprocess.run([gbrain, "maintain", "--status", "--json"], stdout=subprocess.PIPE, stderr=err, text=True,
                            timeout=300)
    s = first_json(st.stdout)
    if st.returncode != 0 or "state" not in s:   # an error body ({"error": ...}) is not a status
        raise ValueError
except (OSError, ValueError, subprocess.SubprocessError):
    s = {}
    unchecked("status_unreadable")

r = r if isinstance(r, dict) else {}
steps = r.get("steps") or []
cursor = r.get("cursor")
failed = sorted(f"{x.get('name')}/{x.get('scope')}/{x.get('code')}" for x in steps if x.get("status") == "fail")
if failed:
    faults["failed"] = "failed:" + ",".join(failed)
backoff = {f"{x.get('name')}/{x.get('scope')}" for x in steps if x.get("reason") == "backed_off"}
backoff |= {f"{f.get('step')}/{f.get('scope')}" for f in r.get("consecutive_failures") or []
            if (f.get("count") or 0) >= BACKOFF_FAILURES}
if s.get("state") == "failing" and s.get("failing"):
    backoff.add(f"{s['failing'].get('step')}/{s['failing'].get('scope')}")
if backoff:
    faults["backoff"] = "backoff:" + ",".join(sorted(backoff))
if s.get("state") == "off":
    faults["off"] = "off:maintenance_auto_false"

# The last closed round: this record's when its round is closed and clean, else the job's own stamp of the last one.
try:
    closed = open(closed_path).read().strip() or None
    ts(closed) if closed else None
except (OSError, ValueError):
    closed = None
if r.get("at") and cursor is None and r.get("status") == "ok" and not failed and not backoff:
    if not closed or ts(r["at"]) > ts(closed):
        closed = r["at"]
        tmp = closed_path + ".tmp"
        with open(tmp, "w") as f:
            f.write(closed + "\n")
        os.replace(tmp, closed_path)
if not closed or age_h(closed) > stale_h or s.get("state") == "overdue":
    faults["stale"] = f"stale:{closed or 'none'}"
if cursor and cursor.get("round_started_at") and age_h(cursor["round_started_at"]) > stale_h:
    faults["open"] = f"open:{cursor['round_started_at']}"
if rc != 0 and not faults:
    faults["failed"] = f"failed:maintain_rc{rc}"

eff = {"status": o.get("status"), "code": o.get("code"), "last_run_at": r.get("at"), "runner": r.get("runner"),
       "record_status": r.get("status"), "round_open": cursor is not None if r else None,
       "round_started_at": (cursor or {}).get("round_started_at"), "closed_at": closed,
       "closed_age_h": round(age_h(closed), 1) if closed else None, "state": s.get("state"),
       "steps": len(steps), "steps_failed": len(failed), "embed_cap_usd": s.get("embed_daily_cap_usd"),
       "faults": sorted(faults.values()) or None}
print(o.get("message", ""))
for x in steps:
    if x.get("status") in ("fail", "warn") or x.get("reason") == "backed_off":
        print(f"  {x.get('status')}: {x.get('name')} ({x.get('scope')}) {x.get('code') or x.get('reason') or ''}")
print("EFFECT " + json.dumps({k: v for k, v in eff.items() if v is not None}, sort_keys=True))
why = {"stale": f"no round closed within {stale_h:g} h (last closed: {closed or 'never'}): upkeep is not happening",
       "open": f"the round open since {(cursor or {}).get('round_started_at')} is older than {stale_h:g} h",
       "failed": "a step failed: " + (", ".join(failed) or faults.get("failed", "")),
       "backoff": "a step is backed off after repeated failures: " + ", ".join(sorted(backoff)),
       "off": "maintenance.auto is off", "refused": o.get("message", ""),
       "unchecked": f"the upkeep record could not be checked ({faults.get('unchecked')})"}
for k in sorted(faults):
    print(f"gbrain upkeep: {why[k]}")
sys.exit(1 if faults else 0)
PY
rm -f "$OUT"
exit "$prc"
