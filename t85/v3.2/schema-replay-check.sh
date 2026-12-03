#!/usr/bin/env bash
# t85/v3.2/schema-replay-check.sh: step 6c fails CLOSED (card t_d6ce2b68, fix 5). Reads the apply-migrations log and
# its rc; any error, failure, cancel or timeout line, or any `action_required`, STOPS the window unless it is one of
# the ACCEPTED lines below (each an operator ruling, named here, not discovered on the day).
#   schema-replay-check.sh <log> <rc>
# Accepted:
#   pages_live_origin_key deferred ... duplicate-origin group(s)   v2 ruling: the origin-twins repair is step 19
# ACCEPT_6C='<regex>' accepts more lines, ONLY by an operator decision written in the receipt before step 6. The
# "[shared-skills] action_required" line is NOT accepted: the 0h ruling opts the default source out instead (RUNBOOK 6c,
# shared-skills-off.sh), and the check runs on the apply-migrations log after the opt-out.
set -euo pipefail
log=${1:?log}; rc=${2:?rc}
[ "$rc" = 0 ] || { echo "6c=STOP apply-migrations rc=$rc"; exit 1; }
# a migration's own progress line ("  80.7   [198] publication_failure_detail..." / "... ✓ name") names it, not an error
bad=$(grep -Ev '^ *([0-9.]+ +)?\[[0-9]+\] (✓ )?[A-Za-z0-9_]+(\.\.\.)? *$' "$log" \
      | grep -Ein 'error|fail|cancel|timeout|timed out|action_required|rolled back' \
      | grep -Eiv 'pages_live_origin_key deferred.*duplicate-origin group' \
      | { if [ -n "${ACCEPT_6C:-}" ]; then grep -Eiv "$ACCEPT_6C"; else cat; fi; } || true)
if [ -n "$bad" ]; then echo "6c=STOP schema replay reported:"; printf '%s\n' "$bad" | head -20; exit 1; fi
grep -Eq 'pages_live_origin_key deferred' "$log" && echo "6c: accepted: $(grep -Eo 'pages_live_origin_key deferred[^.]*' "$log" | head -1)"
echo "6c=ok"
