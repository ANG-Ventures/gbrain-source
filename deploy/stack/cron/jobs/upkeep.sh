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
# What a round writes is upstream's maintenance, unmodified (run.ts unattendedPlan; soft deletes, page repairs and
# derived rows are real). This job does not argue a list of writes: it MEASURES them before each deploy with
# deploy/stack/tools/upkeep-rehearsal on a copy of the brain (README). What it adds is scope, by refusal, before any
# round may write:
#   - only the site's own source (GBRAIN_UPKEEP_OWN_SOURCE, ours `default`): any other source, archived or not, refuses
#     `archive_source_present` (a brain with a conversation archive is not supported by this job: the round would
#     reconcile that archive's access policy even with its switch off, run.ts archiveOn / archive_rescope_pending);
#   - no source local_path (the round would sync that checkout on its own slug scheme): `source_has_local_path`;
#   - the archive switch transcripts.archive.enabled stored as exactly `false` (the job writes it, then compares the
#     stored string, no trimming or case folding): `archive_not_off` / `archive_unchecked`; the site value
#     upkeep_transcripts_archive must be `off`: `archive_site_value_not_off`;
#   - spend: maintenance.embed_daily_usd = GBRAIN_UPKEEP_EMBED_DAILY_USD (site value upkeep_embed_daily_usd, default 0:
#     the embed step skips with embed_cap_off and calls nothing): `embed_cap_not_set` / `embed_cap_unchecked`.
# Locks: gbrainjob holds the shared brain-write lock for the whole run (JOBS brain_lock_wait 0): when the nightly
# import holds it, gbrainjob runs this script with GBRAINJOB_BRAIN_LOCK_BUSY set and it runs nothing, only grades.
#
# Grading: a round is CLEAN when the record's round is closed (cursor null), its status ok, and no step failed, backed
# off or parked. The job keeps the time of the last clean round it saw in $ST/upkeep-closed-at, mirrored to
# $GBRAIN_RECEIPTS_DIR/upkeep.closed-at, where gbrain-stack-watch reads it: upkeep pages for exactly two things, the
# job not reporting in 30 h and no clean round in 30 h (README). The exit code says the same thing as that second page
# (1 = no clean round within STALE_H h); a failed phase, a refusal, a skip or a cut round is in EFFECT only. Printed
# lines carry codes and phase names from the fixed lists below (anything else prints `other`), times and counts.
#
# Time: `maintain` gets the time gbrainjob left this run (GBRAINJOB_DEADLINE, epoch s) minus GRADE_S, then a TERM. A
# TERM'd run writes no record (measured on a copy of the real brain), so the next tick starts the remaining work again;
# a round that never fits one tick never closes clean and pages at 30 h. On that copy (53,093 pages) a full round took
# 110-143 s, against a budget of about 4,500 s.
#
# The round's hour (card t_18c22441): upstream makes the next round due exactly 24 h after the last one STARTED
# (run.ts next_due_at), while cron fires at second 0 and maintain reaches its due check about 1.2 s later. A tick that
# reaches the check a moment before the due instant gets not_due and the round moves to the next hour, for good. So
# when `maintain --status` (already read by the preflight) puts next_due_at less than DUE_WAIT_S ahead, the job sleeps
# until just past it, inside this tick's budget, and then runs maintain: a round that ran in hour H runs in hour H the
# next day whatever the sub-minute timing. A due time further off (the next tick's hour) is left to gbrain's not_due.
set -uo pipefail
ST="${GBRAIN_STATE_DIR:-/state}"
GBRAIN_BIN="${GBRAIN_BIN:-/usr/local/bin/gbrain}"
PSQL="${GBRAIN_PSQL:-psql}"
LOG="$ST/upkeep.log"
LOG_MAX=1048576
STALE_H="${GBRAIN_UPKEEP_STALE_H:-30}"
EMBED_USD="${GBRAIN_UPKEEP_EMBED_DAILY_USD:-0}"
ARCHIVE="${GBRAIN_UPKEEP_TRANSCRIPTS_ARCHIVE:-off}"
OWN_SOURCE="${GBRAIN_UPKEEP_OWN_SOURCE:-default}"
# Every call outside the round has its own timeout, so the script always ends its own run with time to grade:
# preflight <= 4 SQL + 2 SET + 2 STATUS (540 s by default), the grader <= 1 SQL (60 s) inside GRADE_S, which also
# covers maintain's 60 s kill grace; 540 + 600 < gbrainjob's 5100 s (tests/test_stack.py asserts it).
SQL_S="${GBRAIN_UPKEEP_SQL_TIMEOUT_S:-60}"
STATUS_S="${GBRAIN_UPKEEP_STATUS_TIMEOUT_S:-120}"
SET_S="${GBRAIN_UPKEEP_SET_TIMEOUT_S:-60}"
GRADE_S="${GBRAIN_UPKEEP_GRADE_S:-600}"   # kept for grading: maintain's kill grace 60 s + SQL_S + slack
MIN_S="${GBRAIN_UPKEEP_MIN_S:-60}"        # less time left than this: do not start a round slice at all
DUE_WAIT_S="${GBRAIN_UPKEEP_DUE_WAIT_S:-900}"   # next_due_at at most this far ahead: wait for it in this tick
PREFLIGHT_S=$(( 4 * SQL_S + 2 * SET_S + 2 * STATUS_S ))
OUT="$ST/.upkeep-out.json"
STATUS="$ST/.upkeep-status.json"   # the preflight's last `maintain --status`, read again for next_due_at
mkdir -p "$ST"
# The log: 0600 (a CLI error can carry brain text), cut to its last LOG_MAX bytes at the start of a run.
( umask 077; : >>"$LOG"; chmod 600 "$LOG"
  if [ "$(wc -c <"$LOG")" -gt "$LOG_MAX" ]; then tail -c "$LOG_MAX" "$LOG" >"$LOG.cut" && mv -f "$LOG.cut" "$LOG"; fi )
exec 2>>"$LOG"   # stderr (CLI errors, a traceback) goes to the log, never to the receipt tail or a page
: >"$OUT"

status_json() { timeout -k 5 "$STATUS_S" "$GBRAIN_BIN" maintain --status --json 2>>"$LOG"; }
sql() { timeout -k 5 "$SQL_S" "$PSQL" -XqtA -v ON_ERROR_STOP=1 -c "$1" 2>>"$LOG"; }
gset() { timeout -k 5 "$SET_S" "$GBRAIN_BIN" config set "$1" "$2" >>"$LOG" 2>&1; }
# Outcome lines carry a code and fixed text only: no exception message, no setting value, no echoed input.
refuse() { printf '{"status": "refused", "code": "%s"}\n' "$1" >"$OUT"; }
archive_off() {   # 0 = transcripts.archive.enabled is stored as exactly `false`, 1 = it is not, 2 = unreadable
  local v
  v=$(sql "select coalesce((select value = 'false' from config where key = 'transcripts.archive.enabled'), false)") \
    || return 2
  case "$v" in t) return 0 ;; f) return 1 ;; esac
  return 2
}

# The embed cap the runtime reads (maintenance.embed_daily_usd, run.ts readEmbedDailyCapUsd) as `maintain --status`
# reports it (null on a keyless brain): exit 0 equal (or keyless), 3 different, other = no status.
cap_ok() { status_json | tee "$STATUS" | python3 -c 'import json, sys
t = sys.stdin.read()
s = json.loads(t[t.index("{"):])
if "state" not in s:          # an error body ({"error": ...}) is not a status
    sys.exit(4)
c = s.get("embed_daily_cap_usd")
sys.exit(0 if c is None or float(c) == float(sys.argv[1]) else 3)' "$EMBED_USD" 2>>"$LOG"; }

# Sleep until just past next_due_at when it is at most DUE_WAIT_S ahead and the wait leaves this tick GRADE_S + MIN_S.
# Never fails the run: an unreadable status or a due time out of reach means no wait, and gbrain decides as before.
due_wait() { python3 -c 'import datetime, json, sys, time
t = open(sys.argv[1]).read()
due = json.loads(t[t.index("{"):]).get("next_due_at")
w = datetime.datetime.fromisoformat(due.replace("Z", "+00:00")).timestamp() - time.time()
deadline, reserve = sys.argv[3], float(sys.argv[4])
if 0 < w <= float(sys.argv[2]) and (not deadline or float(deadline) - time.time() - w >= reserve):
    time.sleep(w + 0.05)
    print("upkeep: waited %.2f s for next_due_at" % (w + 0.05), file=sys.stderr)' \
    "$STATUS" "$DUE_WAIT_S" "${GBRAINJOB_DEADLINE:-}" "$(( GRADE_S + MIN_S ))" 2>>"$LOG" || true; }

# Everything that must hold before a round may write; a failure writes a refusal into $OUT and runs nothing.
preflight() {
  local n arc=0 crc=0
  case "$OWN_SOURCE" in ''|*[!a-z0-9_-]*) refuse own_source_invalid; return 1 ;; esac
  n=$(sql "select count(*) from sources where id <> '$OWN_SOURCE'") || { refuse sources_unchecked; return 1; }
  [ "$n" = 0 ] || { refuse archive_source_present; return 1; }
  # A local_path gets the per-source sync, lint and backlinks: sync imports that checkout on its own slug scheme
  # (measured on a scratch stack: the brain repo as local_path added 16 duplicate pages) and may soft-delete.
  n=$(sql "select count(*) from sources where local_path is not null") || { refuse sources_unchecked; return 1; }
  [ "$n" = 0 ] || { refuse source_has_local_path; return 1; }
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
cap=""
if [ -n "${GBRAINJOB_BRAIN_LOCK_BUSY:-}" ]; then
  printf '{"status": "skipped", "code": "brain_lock_busy"}\n' >"$OUT"
elif [ -n "${GBRAINJOB_DEADLINE:-}" ] && [ $(( GBRAINJOB_DEADLINE - $(date +%s) )) -lt $(( PREFLIGHT_S + GRADE_S + MIN_S )) ]; then
  printf '{"status": "out_of_time", "code": "no_time_for_preflight"}\n' >"$OUT"
elif preflight; then
  cap="$EMBED_USD"
  due_wait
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

graded=$(python3 - "$OUT" "$rc" "$STALE_H" "$LOG" "$PSQL" "$ST/upkeep-closed-at" "$SQL_S" "${GBRAIN_RECEIPTS_DIR:-}" \
  "$cap" <<'PY'
import datetime, json, os, subprocess, sys
path, rc, stale_h, log, psql, closed_path = sys.argv[1], int(sys.argv[2]), float(sys.argv[3]), *sys.argv[4:7]
sql_s, receipts, cap = float(sys.argv[7]), sys.argv[8], sys.argv[9]
# The only words this job prints. Phases: run.ts unattendedPlan's items and steps (MAINTAIN_SAFE_PHASES, bookkeeping_gc,
# the held repairs, embed, cycle, checkpoint, transcript_archive). Codes: run.ts outcomes and skips, this job's own.
PHASES = {"unindexed_files", "resolve_symbol_edges", "orphans", "bookkeeping_gc", "lint", "backlinks", "sync", "extract",
          "extract_facts", "recompute_emotional_weight", "consolidate", "schema-suggest", "fence_repair",
          "content_repair", "embed", "cycle", "checkpoint", "transcript_archive"}
STATUSES = {"ran", "skipped", "not_due", "refused", "out_of_time"}
CODES = {"maintenance_disabled", "engine_degraded", "migrations_pending", "maintenance_owned_by_autopilot",
         "write_capacity_backpressure", "cycle_already_running", "maintenance_failed", "brain_lock_busy",
         "no_time_for_preflight", "budget_exhausted", "own_source_invalid", "sources_unchecked", "archive_source_present",
         "source_has_local_path", "archive_site_value_not_off", "archive_not_off", "archive_unchecked",
         "embed_cap_invalid", "embed_cap_not_set", "embed_cap_unchecked"}
RUNNERS = {"cron", "serve", "schedule", "autopilot", "cli"}
RECORD_STATUSES = {"ok", "partial", "failed"}
now = datetime.datetime.now(datetime.timezone.utc)


def word(v, allowed):
    return v if isinstance(v, str) and v in allowed else "other"


def ts(s):
    """A time from the brain as printed: parsed and re-formatted (never the stored text). ValueError when not a time."""
    if not isinstance(s, str):
        raise ValueError
    t = datetime.datetime.fromisoformat(s.replace("Z", "+00:00"))
    if t.tzinfo is None:
        raise ValueError
    return t.astimezone(datetime.timezone.utc)


def iso(t):
    return t.strftime("%Y-%m-%dT%H:%M:%SZ")


eff = {}
try:
    o = json.loads((lambda t: t[t.index("{"):])(open(path).read()))
except (OSError, ValueError):
    o = None
    eff["unchecked"] = "no_outcome"
o = o if isinstance(o, dict) else {}
eff["status"] = word(o.get("status"), STATUSES) if o else "other"
if o.get("code"):
    eff["code"] = word(o.get("code"), CODES)

r = o.get("record")
if not isinstance(r, dict):   # a skip, a refusal or a stopped run carries no record: read the persisted one
    try:
        q = subprocess.run([psql, "-XqtA", "-v", "ON_ERROR_STOP=1", "-c",
                            "select value from config where key = 'maintenance.last_run'"],
                           stdout=subprocess.PIPE, stderr=open(log, "a"), text=True, timeout=sql_s)
        if q.returncode != 0:
            raise ValueError
        r = json.loads(q.stdout) if q.stdout.strip() else None
        if r is not None and not isinstance(r, dict):
            raise ValueError
    except (OSError, ValueError, subprocess.SubprocessError):
        r = None
        eff["unchecked"] = "record_unreadable"
if isinstance(r, dict):
    try:                  # a record that parses but whose `at` is not a time, or whose steps are not a list
        at, cursor, steps = ts(r.get("at")), r.get("cursor"), r.get("steps") or []
        if not isinstance(steps, list):
            raise ValueError
        steps = [x for x in steps if isinstance(x, dict)]
    except ValueError:
        r = None
        eff["unchecked"] = "record_unreadable"
if isinstance(r, dict):
    bad = [x for x in steps if x.get("status") == "fail" or x.get("reason") in ("backed_off", "parked")]
    phases = sorted({word(x.get("name"), PHASES) for x in bad})
    eff.update(last_run_at=iso(at), runner=word(r.get("runner"), RUNNERS),
               record_status=word(r.get("status"), RECORD_STATUSES), round_open=cursor is not None,
               steps=len(steps), phases_failed=phases)
    clean = cursor is None and r.get("status") == "ok" and not bad
else:
    clean = False

# The last clean round: this record's when it is clean and newer, else the job's own stamp of the last one.
try:
    closed = ts(open(closed_path).read().strip())
except (OSError, ValueError):
    closed = None
if clean and (closed is None or at > closed):
    closed = at
# Written every tick that knows one, so the watch's copy follows the job's own (the watch reads only the receipts dir).
for p in ([closed_path] + ([os.path.join(receipts, "upkeep.closed-at")] if receipts else [])) if closed else []:
    try:
        with open(p + ".tmp", "w") as f:
            f.write(iso(closed) + "\n")
        os.replace(p + ".tmp", p)
    except OSError:
        eff["unchecked"] = "stamp_unwritable"
if closed:
    eff.update(closed_at=iso(closed), closed_age_h=round((now - closed).total_seconds() / 3600, 1))
if cap:
    eff["embed_cap_usd"] = float(cap)
stale = closed is None or (now - closed).total_seconds() > stale_h * 3600
if stale:
    eff["no_clean_round_h"] = stale_h

print(f"gbrain upkeep: {eff['status']}" + (f" ({eff['code']})" if eff.get("code") else ""))
for p in eff.get("phases_failed") or []:
    print(f"  not clean: {p}")
print("EFFECT " + json.dumps(eff, sort_keys=True))
if stale:
    print(f"gbrain upkeep: no clean round closed within {stale_h:g} h; failed in the last round: "
          + (", ".join(eff.get("phases_failed") or []) or "none recorded"))
sys.exit(1 if stale else 0)
PY
)
prc=$?
if [ "$prc" -gt 1 ] || ! printf '%s\n' "$graded" | grep -q '^EFFECT '; then   # the grader itself broke: still one EFFECT
  graded='gbrain upkeep: other
EFFECT {"status": "other", "unchecked": "grader_failed"}'
  prc=1
fi
printf '%s\n' "$graded"
rm -f "$OUT" "$STATUS"
exit "$prc"
