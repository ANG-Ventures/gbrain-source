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
#   transcript_archive: NOT run from here. The archive is not upkeep on our install (it ensures a `conversations` source,
#     which a personal single-user brain searches by default, writes five transcripts.archive.* config rows, and an
#     empty backfill marks history done for good). maintain has no flag that leaves one item out, so this job holds the
#     archive's own switch, transcripts.archive.enabled, at false (site value upkeep_transcripts_archive, must be off)
#     before anything runs, and refuses by name when it cannot (run.ts runUnattendedMaintenance: archiveOn).
#   embed (keyed brain): the one metered step, under maintenance.embed_daily_usd per UTC day (run.ts
#     embedWithinDailyCap). This job sets that key to GBRAIN_UPKEEP_EMBED_DAILY_USD (site value
#     upkeep_embed_daily_usd, default 0 = the step skips with embed_cap_off and calls nothing) before anything runs,
#     and refuses by name when it cannot. The cap is admitted by estimate: a budget, not a ceiling.
#   held on a keyed brain: fence_repair, content_repair. Never: the page purge, a chat-model phase, a paid phase.
#   Limit: on a MANAGED brain a consolidation can queue embedding effects outside the cap
#   (src/core/maintenance/prepared-maintenance.ts:844-851). Ours is unmanaged.
#
# Locks: gbrainjob holds the shared brain-write lock for the whole run (JOBS brain_lock_wait 0): when the nightly
# import holds it, gbrainjob runs this script with GBRAINJOB_BRAIN_LOCK_BUSY set and it runs nothing, only grades.
#
# Green (exit 0) only when the last round CLOSED within STALE_H hours and nothing in the record is failing. Every
# tick, whatever it did, grades: the last closed round (the record's `at` when its cursor is null and it is ok; else
# $ST/upkeep-closed-at, which this job writes only when it sees a closed ok round), an open round older than STALE_H,
# failed steps, a step in back-off or at UPKEEP_BACKOFF_FAILURES consecutive failures, and `maintain --status`
# (failing, overdue, off, or unreadable). Each fault has a key constant for the fault's life (one per failing step and
# one per backed-off step, so a step that stays failed keeps its key whatever the other steps do); EFFECT `faults`
# lists them, and gbrain-stack-watch pages once per key. Printed lines carry codes, phase names and counts only.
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
ARCHIVE="${GBRAIN_UPKEEP_TRANSCRIPTS_ARCHIVE:-off}"
# Every call outside the round has its own timeout, so the script always ends its own run with time to grade:
# preflight <= 4 SQL + 2 SET + 2 STATUS (540 s by default), the grader <= 1 SQL + 1 STATUS (180 s) inside GRADE_S,
# which also covers maintain's 60 s kill grace; 540 + 600 < gbrainjob's 5100 s (tests/test_stack.py asserts it).
SQL_S="${GBRAIN_UPKEEP_SQL_TIMEOUT_S:-60}"
STATUS_S="${GBRAIN_UPKEEP_STATUS_TIMEOUT_S:-120}"
SET_S="${GBRAIN_UPKEEP_SET_TIMEOUT_S:-60}"
GRADE_S="${GBRAIN_UPKEEP_GRADE_S:-600}"   # kept for grading: maintain's kill grace 60 s + SQL_S + STATUS_S + slack
MIN_S="${GBRAIN_UPKEEP_MIN_S:-60}"        # less time left than this: do not start a round slice at all
PREFLIGHT_S=$(( 4 * SQL_S + 2 * SET_S + 2 * STATUS_S ))
OUT="$ST/.upkeep-out.json"
mkdir -p "$ST"
exec 2>>"$LOG"   # stderr (CLI errors, a traceback) goes to the log, never to the receipt tail or a page
: >"$OUT"

status_json() { timeout -k 5 "$STATUS_S" "$GBRAIN_BIN" maintain --status --json 2>>"$LOG"; }
sql() { timeout -k 5 "$SQL_S" "$PSQL" -XqtA -v ON_ERROR_STOP=1 -c "$1" 2>>"$LOG"; }
gset() { timeout -k 5 "$SET_S" "$GBRAIN_BIN" config set "$1" "$2" >>"$LOG" 2>&1; }
# Outcome lines carry a code and fixed text only: no exception message, no setting value, no echoed input.
refuse() { printf '{"status": "refused", "code": "%s"}\n' "$1" >"$OUT"; }
archive_off() {   # 0 = transcripts.archive.enabled reads off, 1 = it does not, 2 = unreadable
  local v
  v=$(sql "select coalesce((select value from config where key = 'transcripts.archive.enabled'), '')") || return 2
  case "$(printf '%s' "$v" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')" in 0|false|off|no) return 0 ;; esac
  return 1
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
  local n arc=0 crc=0
  n=$(sql "select count(*) from sources where local_path is not null and not archived") \
    || { refuse sources_unchecked; return 1; }
  [ "$n" = 0 ] || { refuse source_has_local_path; return 1; }
  # The conversation archive is not upkeep here: its switch is held off (header). An `on` site value is refused.
  [ "$ARCHIVE" = off ] || { refuse archive_site_value_not_off; return 1; }
  archive_off || arc=$?
  if [ "$arc" = 1 ]; then
    gset transcripts.archive.enabled false || true
    arc=0; archive_off || arc=$?
  fi
  [ "$arc" != 1 ] || { refuse archive_not_off; return 1; }
  [ "$arc" = 0 ] || { refuse archive_unchecked; return 1; }
  python3 -c 'import sys; v = float(sys.argv[1]); sys.exit(0 if 0 <= v < float("inf") else 1)' "$EMBED_USD" 2>/dev/null \
    || { refuse embed_cap_invalid; return 1; }
  cap_ok || crc=$?
  if [ "$crc" = 3 ]; then
    gset maintenance.embed_daily_usd "$EMBED_USD" || true
    crc=0; cap_ok || crc=$?
  fi
  [ "$crc" != 3 ] || { refuse embed_cap_not_set; return 1; }
  [ "$crc" = 0 ] || { refuse embed_cap_unchecked; return 1; }
}

rc=0
if [ -n "${GBRAINJOB_BRAIN_LOCK_BUSY:-}" ]; then
  printf '{"status": "skipped", "code": "brain_lock_busy"}\n' >"$OUT"
elif [ -n "${GBRAINJOB_DEADLINE:-}" ] && [ $(( GBRAINJOB_DEADLINE - $(date +%s) )) -lt $(( PREFLIGHT_S + GRADE_S + MIN_S )) ]; then
  printf '{"status": "out_of_time", "code": "no_time_for_preflight"}\n' >"$OUT"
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
      printf '{"status": "out_of_time", "code": "budget_exhausted"}\n' >"$OUT"
      rc=0
    fi
  fi
fi

prc=0
python3 - "$OUT" "$rc" "$STALE_H" "$GBRAIN_BIN" "$LOG" "$PSQL" "$ST/upkeep-closed-at" "$SQL_S" "$STATUS_S" <<'PY' || prc=$?
import datetime, json, os, re, subprocess, sys
path, rc, stale_h, gbrain, log, psql, closed_path = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), *sys.argv[4:8]
sql_s, status_s = float(sys.argv[8]), float(sys.argv[9])
BACKOFF_FAILURES = 3          # run.ts UPKEEP_BACKOFF_FAILURES
now = datetime.datetime.now(datetime.timezone.utc)
# One key per fault, constant for that fault's life: one per failing step, one per backed-off step, one per class
# otherwise. gbrain-stack-watch pages once per key, so a step that stays failed pages once whatever others do.
faults: set[str] = set()
classes: set[str] = set()


def tok(v):
    """A code, phase or source name as printed: [a-z0-9_.-], else `other` (never free text from the brain)."""
    v = str(v if v is not None else "none")
    return v if re.fullmatch(r"[A-Za-z0-9_.:-]{1,64}", v) else "other"


def fault(cls, key):
    classes.add(cls)
    faults.add(f"{cls}:{key}")


def ts(s):
    return datetime.datetime.fromisoformat(str(s).replace("Z", "+00:00"))


def age_h(s):
    return (now - ts(s)).total_seconds() / 3600


def first_json(text):
    return json.loads(text[text.index("{"):])


try:
    o = first_json(open(path).read())
except (OSError, ValueError):
    o = None
    fault("unchecked", f"no_outcome_rc{rc}")
o = o if isinstance(o, dict) else {}
if o.get("status") == "refused":
    fault("refused", tok(o.get("code")))
elif o.get("status") == "ran" and not o.get("record"):     # run.ts: `Upkeep stopped` (an exception) carries no record
    fault("failed", "run/" + tok(o.get("code") or "maintenance_failed"))

r = o.get("record")
if not r:   # a skip, a refusal or a stopped run carries no record: read the persisted one
    try:
        q = subprocess.run([psql, "-XqtA", "-v", "ON_ERROR_STOP=1", "-c",
                            "select value from config where key = 'maintenance.last_run'"],
                           stdout=subprocess.PIPE, stderr=open(log, "a"), text=True, timeout=sql_s)
        if q.returncode != 0:
            raise ValueError
        r = json.loads(q.stdout) if q.stdout.strip() else None
    except (OSError, ValueError, subprocess.SubprocessError):
        r = None
        fault("unchecked", "record_unreadable")
try:
    with open(log, "a") as err:
        st = subprocess.run([gbrain, "maintain", "--status", "--json"], stdout=subprocess.PIPE, stderr=err, text=True,
                            timeout=status_s)
    s = first_json(st.stdout)
    if st.returncode != 0 or "state" not in s:   # an error body ({"error": ...}) is not a status
        raise ValueError
except (OSError, ValueError, subprocess.SubprocessError):
    s = {}
    fault("unchecked", "status_unreadable")

r = r if isinstance(r, dict) else {}
steps = [x for x in (r.get("steps") or []) if isinstance(x, dict)]
cursor = r.get("cursor")
failed = sorted({f"{tok(x.get('name'))}/{tok(x.get('scope'))}/{tok(x.get('code'))}" for x in steps
                 if x.get("status") == "fail"})
for f in failed:
    fault("failed", f)
backoff = {f"{tok(x.get('name'))}/{tok(x.get('scope'))}" for x in steps if x.get("reason") == "backed_off"}
backoff |= {f"{tok(f.get('step'))}/{tok(f.get('scope'))}" for f in r.get("consecutive_failures") or []
            if isinstance(f, dict) and (f.get("count") or 0) >= BACKOFF_FAILURES}
if s.get("state") == "failing" and isinstance(s.get("failing"), dict):
    backoff.add(f"{tok(s['failing'].get('step'))}/{tok(s['failing'].get('scope'))}")
for b in sorted(backoff):
    fault("backoff", b)
if s.get("state") == "off":
    fault("off", "maintenance_auto_false")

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
    fault("stale", tok(closed or "none"))
if isinstance(cursor, dict) and cursor.get("round_started_at") and age_h(cursor["round_started_at"]) > stale_h:
    fault("open", tok(cursor["round_started_at"]))
if rc != 0 and not faults:
    fault("failed", f"maintain_rc{rc}")

eff = {"status": tok(o.get("status")), "code": tok(o.get("code")) if o.get("code") else None,
       "last_run_at": tok(r.get("at")) if r.get("at") else None, "runner": tok(r.get("runner")) if r.get("runner") else None,
       "record_status": tok(r.get("status")) if r.get("status") else None, "round_open": cursor is not None if r else None,
       "round_started_at": tok((cursor or {}).get("round_started_at")) if (cursor or {}).get("round_started_at") else None,
       "closed_at": tok(closed) if closed else None, "closed_age_h": round(age_h(closed), 1) if closed else None,
       "state": tok(s.get("state")) if s.get("state") else None, "steps": len(steps), "steps_failed": len(failed),
       "embed_cap_usd": s.get("embed_daily_cap_usd") if isinstance(s.get("embed_daily_cap_usd"), (int, float)) else None,
       "faults": sorted(faults) or None}
print(f"gbrain upkeep: {eff['status']}" + (f" ({eff['code']})" if eff["code"] else ""))
for x in steps:
    if x.get("status") in ("fail", "warn") or x.get("reason") == "backed_off":
        print(f"  {tok(x.get('status'))}: {tok(x.get('name'))} ({tok(x.get('scope'))}) {tok(x.get('code') or x.get('reason'))}")
print("EFFECT " + json.dumps({k: v for k, v in eff.items() if v is not None}, sort_keys=True))
why = {"stale": f"no round closed within {stale_h:g} h: upkeep is not happening",
       "open": f"a round has been open for more than {stale_h:g} h",
       "failed": f"{len(failed) or 1} step(s) failed", "backoff": f"{len(backoff)} step(s) backed off after repeated failures",
       "off": "maintenance.auto is off", "refused": "refused before the round (see the refused: key)",
       "unchecked": "the upkeep record could not be checked"}
for k in sorted(classes):
    print(f"gbrain upkeep: {why[k]}")
sys.exit(1 if faults else 0)
PY
rm -f "$OUT"
exit "$prc"
