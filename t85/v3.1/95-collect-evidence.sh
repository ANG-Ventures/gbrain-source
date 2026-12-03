#!/bin/bash
# t85/v3.1/95-collect-evidence.sh: copy the rehearsal's aggregate outputs into the repo's evidence dir (run on ace-media,
# then rsync the dir back). No row text: the request logs hold counts only; the run stderr files are NOT copied (their
# failure lines name page slugs); any slug that reached a step log ("First error: <slug>: ...") is masked.
. "$(dirname "$0")/lib.sh"
O=$D/evidence; rm -rf "$O"; mkdir -p "$O/e2e" "$O/embed"
mask() { sed -E 's#(First error: )[^:]+: #\1<slug>: #; s#^([[:space:]]*)[^ ][^:]*(: \[embed\(openai)#\1<slug>\2#'; }
for f in e2e-seg1.out e2e-seg2.out e2e-seg3.out e2e-seg4.out e2e-seg5.out e2e-seg6.out; do [ -f "$D/$f" ] && mask <"$D/$f" >"$O/e2e/$f"; done
for f in 55-embed-smoke.out 57-standby-drill.out 58c-special-token.out 56b-tail.out 56c-diag.out 56d-resume.out; do [ -f "$D/logs/$f" ] && mask <"$D/logs/$f" >"$O/$f"; done
cp "$D/logs/fresh-init.log" "$O/fresh-init.log" 2>/dev/null || true
[ -d "$D/logs/schema" ] && cp "$D/logs/schema/diff-before.txt" "$D/logs/schema/diff-after.txt" "$O/" 2>/dev/null || true
# request logs: counts only by construction (52 never logs input text); keep them compressed
for f in "$D"/logs/embed/*.jsonl; do gzip -c "$f" >"$O/embed/$(basename "$f").gz"; done
for f in "$D"/logs/embed/stale-*.json; do cp "$f" "$O/embed/"; done
for f in "$D"/logs/embed/run-*.out; do [ -f "$f" ] && mask <"$f" >"$O/embed/$(basename "$f")"; done
sed -E 's#^[^:]+: #<slug>: #' "$D/logs/embed/sample-real.out" >"$O/embed/sample-real.out"   # one line per sampled page
sed -E 's/[[:cntrl:]]\[[0-9;]*m//g' "$D/logs/green-gbrain_v060/drain.log" | grep -E 'projections drain:|remaining:' >"$O/drain-summary.log" || true   # summary lines only
grep -E 'deferred|action_required|version|Applied|✓|✗' "$D/logs/green-gbrain_v060/migrate.log" 2>/dev/null | head -400 >"$O/migrate-summary.log" || true
du -sh "$O"; find "$O" -type f | wc -l
