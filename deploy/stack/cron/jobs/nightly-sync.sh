#!/bin/bash
# jobs/nightly-sync.sh: ingest new/changed brain-repo files into gbrain, then extract links and commit the brain
# repo snapshot (card t_ab2fcba3). The container port of hermes-home scripts/gbrain-nightly-sync.sh (cron row
# 9b1a4fdaaa2a); the same roots, freshness check, audit-lock skip counter and chunked import.
# What stays on the host: the workflow-observer export (hermes-home scripts/workflow-observer/gbrain-sync.py)
# and hermes-sessions-export write INTO the brain repo from hermes data; they are producers, not this job, and
# keep running there before 03:30 (the cutover runbook lists the row edit).
# What is gone: the launchctl bootout/bootstrap PGLite dance (engine=postgres since 2026-07-09; dead code on host).
# Spend (t_d5143888): the import runs with --no-embed and the job then embeds with `gbrain maintain --embed-only`,
# which spends from upkeep's daily budget (maintenance.embed_daily_usd, ledger maintenance.embed_spend): one budget
# for every embed call the brain's cron jobs make. On 12-18 the inline import embed spent about 4.2 USD (49,048 book
# chunks) while that cap read 1. A night that reaches the cap stops embedding, leaves the rest stale for the next run
# (upkeep's embed step or the next night) and says so in the EFFECT line: embed_reason daily_cap_reached, what the cap
# still allows (embed_left_usd) and the chunks still waiting (embed_stale_chunks).
# Paths: the brain repo is bind-mounted at its HOST path ($GBRAIN_HOME/brain, e.g. /Users/alexgierczyk/gbrain/brain):
# gbrain records the imported root's absolute path in ingest_log.source_ref and ingest-chunked's readback compares
# against it, so the container must import from the same path the launchd job did. State lives on /state (stamp,
# skip counter, audit lock, logs).
# Exit 0 green or nothing new; 1 failure (gbrainjob records it; the host watch pages).
set -euo pipefail
GB="${GBRAIN_HOME:?GBRAIN_HOME unset}"
BRAIN="$GB/brain"
ST="${GBRAIN_STATE_DIR:-/state}"
LIB="${GBRAIN_CRON_LIB:-/opt/gbrain-cron/lib}"
. "$LIB/import-exts.sh"
LOG="$ST/nightly-sync.log"
STAMP="$ST/last-nightly-sync"
# the roots the last successful run imported (configured and present then), space-separated in config order, after
# the stamp mtime (ns) that same run wrote: "<mtime_ns> <root> <root>...". The fast path below is taken only when the
# stamp still carries that mtime AND the roots equal the roots configured and present now (reviewer c4b01593a8e6;
# 0d8f05b261a2: an older job or the cutover stamp copy moves the stamp without the record, which is a full pass)
STAMP_ROOTS="$STAMP.roots"
mtime_ns() { python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$1" 2>/dev/null || true; }
SKIPS_FILE="$ST/nightly-skips"
# The files the last full pass could not import because gbrain refuses their slug (over 255 characters), over all roots
# ($ST/ingest-chunk.log is per root). They do not fail the night and never pass unsaid: the count and the first five
# names go into the receipt, and gbrain-stack-watch keeps a finding open until none is left. While there is one, no night
# takes the fast path below: the fix is a rename, and mv keeps the mtime.
REFUSED="$ST/.nightly-refused"
refused_fields() {
  [ -s "$REFUSED" ] || return 0
  python3 -c 'import json, sys
names = open(sys.argv[1], encoding="utf-8", errors="replace").read().splitlines()
print(json.dumps({"files_refused": len(names), "files_refused_names": names[:5]})[1:-1] + ", ")' "$REFUSED"
}
AUDIT_LOCK="$ST/.audit-lock"
# the import roots are a site value (site/site.toml nightly_roots, rendered comma-separated): no built-in default
ROOTS="${GBRAIN_IMPORT_ROOTS:?GBRAIN_IMPORT_ROOTS unset (gbrainctl render writes it from site/site.toml)}"
ROOTS="${ROOTS//,/ }"
[ -n "${ROOTS//[[:space:]]/}" ] || { echo "GBRAIN_IMPORT_ROOTS names no import root (${GBRAIN_IMPORT_ROOTS})" >&2; exit 1; }
DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1

fail() { echo "gbrain-nightly-sync FAILED: $1"; exit 1; }
[ -d "$BRAIN" ] || fail "brain repo not mounted at $BRAIN"

# A configured root that is not in the brain repo is named in the EFFECT; a night where NONE is found is a failure
# (exit 1, stamp kept): otherwise it reads "nothing new" or imports nothing, and every later night does the same.
MISSING=""
PRESENT=""
n_found=0
for R in $ROOTS; do
  if [ -d "$BRAIN/$R" ]; then n_found=$((n_found + 1)); PRESENT="${PRESENT:+$PRESENT }$R"; else MISSING="${MISSING:+$MISSING, }\"$R\""; fi
done
if [ "$n_found" = 0 ]; then
  echo "EFFECT {\"roots_imported\": 0, \"roots_missing\": [$MISSING]}"
  fail "none of the import roots is in $BRAIN (GBRAIN_IMPORT_ROOTS=$GBRAIN_IMPORT_ROOTS)"
fi

skips_read() { local n; n=$(cat "$SKIPS_FILE" 2>/dev/null || true); case "$n" in ''|*[!0-9]*) n=0 ;; esac; echo "$n"; }
skips_write() { echo "$1" > "$SKIPS_FILE.tmp.$$" && mv -f "$SKIPS_FILE.tmp.$$" "$SKIPS_FILE"; }
AUDIT_LOCK_HELD=0
release_audit_lock() {
  [ "$AUDIT_LOCK_HELD" = 1 ] && python3 "$LIB/audit_lock.py" release --path "$AUDIT_LOCK" --pid "$$" --quiet --ok-if-missing 2>>"$LOG" || true
}

# Anything new under an import root since the last successful run? Every extension the import takes counts.
# The stamp is global, so it answers that only for the roots the last run imported: a root added since (or one
# that reappeared) may hold only files older than the stamp. A root list that differs from the recorded one, a
# record written for another stamp value (a rollback job or the cutover copy moved the stamp), or no record at all
# (a stamp from before the record existed) means a full pass.
NAMES=()
for e in $GBRAIN_IMPORT_EXTS; do NAMES+=(${NAMES[@]:+-o} -name "*.$e"); done
NEW=""
for R in $ROOTS; do
  if [ -d "$BRAIN/$R" ]; then
    NEW=$(find "$BRAIN/$R" \( "${NAMES[@]}" \) -newer "$STAMP" 2>/dev/null | head -1 || true)
    [ -n "$NEW" ] && break
  fi
done
if [ "$DRY_RUN" = 0 ] && [ -f "$STAMP" ] && [ -z "$NEW" ] && [ ! -s "$REFUSED" ] \
   && [ "$(cat "$STAMP_ROOTS" 2>/dev/null || true)" = "$(mtime_ns "$STAMP") $PRESENT" ]; then
  skips_write 0
  echo "EFFECT {\"nothing_new\": 1, \"roots_missing\": [$MISSING]}"
  exit 0
fi

rc=0
python3 "$LIB/audit_lock.py" acquire --path "$AUDIT_LOCK" --pid "$$" --owner nightly-sync --quiet 2>>"$LOG" || rc=$?
if [ "$rc" = 75 ]; then
  n=$(( $(skips_read) + 1 )); skips_write "$n" || fail "skipped (audit lock held) and could not record the skip"
  echo "gbrain-nightly-sync skipped: audit lock held at $AUDIT_LOCK (consecutive skips: $n)"
  [ "$n" -ge 3 ] && fail "skipped $n nights in a row (audit lock held at $AUDIT_LOCK); the brain is not being ingested"
  echo "EFFECT {\"skipped_audit_lock\": $n}"
  exit 0
elif [ "$rc" != 0 ]; then
  fail "audit lock acquire rc=$rc"
fi
AUDIT_LOCK_HELD=1
trap release_audit_lock EXIT
skips_write 0

INGEST_PID=""
forward() { [ -n "$INGEST_PID" ] && kill -TERM "$INGEST_PID" 2>/dev/null; wait "$INGEST_PID" 2>/dev/null || true; fail "terminated by $1"; }
trap 'forward TERM' TERM
trap 'forward INT' INT

n_roots=0
IMPORTED=""
[ "$DRY_RUN" = 1 ] || : > "$REFUSED"
for R in $ROOTS; do
  [ -d "$BRAIN/$R" ] || continue
  if [ "$DRY_RUN" = 1 ]; then echo "DRY-RUN: would import $BRAIN/$R"; continue; fi
  irc=0
  GBRAIN_DIR="$GB" GBRAIN_CMD=/usr/local/bin/gbrain GBRAIN_PSQL_DIRECT=1 INGEST_NO_EMBED=1 INGEST_LOG="$ST/ingest-chunk.log" \
    bash "$LIB/ingest-chunked.sh" "$BRAIN/$R" >/dev/null 2>>"$LOG" &
  INGEST_PID=$!
  wait "$INGEST_PID" || irc=$?
  INGEST_PID=""
  [ "$irc" = 0 ] || fail "import $R rc=$irc (see $LOG and $ST/ingest-chunk.log)"
  sed -n "s|^REFUSED: |$R/|p" "$ST/ingest-chunk.log" 2>/dev/null >>"$REFUSED" || true
  n_roots=$((n_roots + 1))
  IMPORTED="${IMPORTED:+$IMPORTED }$R"
done
[ "$DRY_RUN" = 1 ] || [ "$n_roots" -gt 0 ] || fail "imported from no root (GBRAIN_IMPORT_ROOTS=$GBRAIN_IMPORT_ROOTS)"

if [ "$DRY_RUN" = 1 ]; then
  echo "DRY-RUN: would run gbrain extract --stale, touch $STAMP, and commit the brain snapshot if changed"
  exit 0
fi
# Link + timeline extraction for the pages the import just wrote (import itself writes no wikilink/markdown edges).
# gbrain has no `extract-links` verb at v0.48 or v0.60 (the old line failed every night as "Unknown command"; card
# t_85d4af12). `extract --stale` is the cron-safe incremental sweep: DB source, only pages whose links_extracted_at
# lags updated_at, and a time budget after which the next night resumes. The budget is what is left of gbrainjob's
# 3600 s job timeout minus 600 s for the git snapshot, capped at gbrain's own 30 min default. A failure here does not
# fail the import: it shows as "extract": "fail" in the EFFECT line the receipt carries.
GBRAIN_BIN="${GBRAIN_BIN:-/usr/local/bin/gbrain}"
# Embedding within the day's cap (header). At most 1800 s, and never into the last 900 s of the job timeout (extract +
# snapshot). A failure or a timeout does not fail the import: the EFFECT line carries it, and the chunks stay stale for
# the next run. A run killed mid-step leaves the rest of the day's cap booked as spent (run.ts embedWithinDailyCap).
EMBED_OUT="$ST/.nightly-embed.json"
embed_fields='"embed": "skipped_no_time"'
ebudget=$(( 3600 - SECONDS - 900 )); [ "$ebudget" -gt 1800 ] && ebudget=1800
if [ "$ebudget" -ge 60 ]; then
  embrc=0
  timeout -k 30 "$ebudget" "$GBRAIN_BIN" maintain --embed-only --json >"$EMBED_OUT" 2>>"$LOG" || embrc=$?
  embed_fields=$(python3 -c 'import json, sys
t = open(sys.argv[1]).read()
try:
    o = json.JSONDecoder().raw_decode(t[t.index("{"):])[0]
    s, e = o["step"], o["embed"]
    f = {"embed": s["status"], "embed_reason": s.get("code") or s.get("reason") or "", "embed_spent_today_usd": e["spent_today_usd"],
         "embed_cap_usd": e["cap_usd"], "embed_left_usd": o["left_usd"], "embed_stale_chunks": o["stale_chunks"]}
    if o.get("stale_chunks_error"):
        f["embed_stale_error"] = o["stale_chunks_error"]["code"]
except Exception:
    f = {"embed": "fail", "embed_reason": "no_result"}
if sys.argv[2] != "0":
    f["embed"], f["embed_rc"] = "fail", int(sys.argv[2])
print(json.dumps(f)[1:-1])' "$EMBED_OUT" "$embrc" 2>>"$LOG") || embed_fields='"embed": "fail", "embed_reason": "unreadable"'
  echo "gbrain-nightly-sync: embed {$embed_fields}" >>"$LOG"
fi
budget=$(( 3600 - SECONDS - 600 )); [ "$budget" -gt 1800 ] && budget=1800
extract=ok; erc=0
if [ "$budget" -lt 60 ]; then
  extract=skipped_no_time
  echo "gbrain-nightly-sync: extract --stale skipped (${SECONDS}s used of the 3600 s job timeout)" >>"$LOG"
else
  GBRAIN_EXTRACT_TIME_BUDGET_MS=$(( budget * 1000 )) "$GBRAIN_BIN" extract --stale >>"$LOG" 2>&1 || erc=$?
  if [ "$erc" != 0 ]; then
    extract=fail
    echo "gbrain-nightly-sync: extract --stale rc=$erc (import kept; next night retries the stale pages)" >>"$LOG"
  fi
fi
# The brain repo's index is shared with host-side git (exporters, the GitHub mirror). Through the bind mount the
# container sees other inode/dev/uid/ctime values than the host, so default stat checks would rehash every file
# (18 GB) on each side after the other wrote the index. Compare mtime + size only (measured in the proof: the first
# `git add -A` over the mount re-read the whole tree). The cutover sets the same two keys in the repo config.
# A git failure fails the run and leaves the stamp where it was, so the next night retries the snapshot
# (Prism 5c4347a17373: a swallowed add/commit error used to advance the stamp with no snapshot).
G=(git -C "$BRAIN" -c core.checkStat=minimal -c core.trustctime=false)
committed=0
"${G[@]}" add -A 2>>"$LOG" || fail "git add in $BRAIN failed (see $LOG)"
drc=0
"${G[@]}" diff --cached --quiet 2>>"$LOG" || drc=$?
case "$drc" in
  0) ;;
  1) "${G[@]}" -c user.name="${GBRAIN_GIT_NAME:-gbrain-cron}" -c user.email="${GBRAIN_GIT_EMAIL:-gbrain-cron@localhost}" \
       commit -q -m "nightly sync: $(date +%F) incremental ingest" 2>>"$LOG" || fail "git commit in $BRAIN failed (see $LOG)"
     committed=1 ;;
  *) fail "git diff --cached in $BRAIN rc=$drc (see $LOG)" ;;
esac
# move the stamp, then record the imported roots under the stamp value just written (a crash between the two leaves
# a record for the older stamp value: a full pass)
touch "$STAMP"
SNS=$(mtime_ns "$STAMP")
[ -n "$SNS" ] || fail "could not read the mtime of $STAMP"
{ echo "$SNS $IMPORTED" > "$STAMP_ROOTS.tmp.$$" && mv -f "$STAMP_ROOTS.tmp.$$" "$STAMP_ROOTS"; } \
  || fail "could not record the imported roots at $STAMP_ROOTS"
echo "EFFECT {$(refused_fields)\"roots_imported\": $n_roots, \"brain_committed\": $committed, $embed_fields, \"extract\": \"$extract\", \"extract_rc\": $erc, \"roots_missing\": [$MISSING]}"
