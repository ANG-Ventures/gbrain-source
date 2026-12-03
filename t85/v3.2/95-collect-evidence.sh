#!/bin/bash
# t85/v3.1/95-collect-evidence.sh: copy the v3.1 re-rehearsal's aggregate outputs into $D/evidence (run on ace-media,
# then rsync the dir back into the repo). No row text: the step logs carry counts and statement shapes; server logs and
# the raw postgres log are NOT copied. The item-4 experiment's logs go to evidence/item4.
. "$(dirname "$0")/lib.sh"
O=$D/evidence; rm -rf "$O"; mkdir -p "$O/item4"
for f in r0-restore.out e2e-seg1.out e2e-seg2b.out e2e-seg3.out e2e-seg4.out e2e-seg5.out; do [ -f "$D/$f" ] && cp "$D/$f" "$O/"; done
cp "$D/logs/item4/e2e-seg2-exclude-hnsw.out" "$D/logs/item4/migrate-exclude-hnsw.log" "$O/item4/" 2>/dev/null || true
grep -E "06:2[3-9]|06:3[01]" "$D/logs/item4/pg-errors.log" >"$O/item4/pg-errors-6c.log" 2>/dev/null || true
sed -E 's/[[:cntrl:]]\[[0-9;]*m//g' "$D/logs/green-gbrain_v060/drain.log" | grep -E 'drain:|remaining:' >"$O/drain-summary.log" || true
grep -E 'deferred|version|behind|failed|applied' "$D/logs/green-gbrain_v060/migrate.log" | head -50 >"$O/migrate-summary.log" || true
du -sh "$O"; find "$O" -type f | wc -l
