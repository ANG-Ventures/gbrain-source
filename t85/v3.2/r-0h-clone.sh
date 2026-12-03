#!/bin/bash
# t85/v3.2/r-0h-clone.sh (rehearsal, ace-media; card t_c36de475 item 2): a v0.60 clone of the pre-upgrade dump in the
# v3 clone's state (schema replayed 145 -> 344 by v0.60's own apply-migrations, as RUNBOOK 6b/6c), then the 0.53.0
# shared-skills migration's dry-run. No key, --network none postgres, no live host. Output: counts and source ids only.
#   database gbrain_0h (not gbrain_v060: the launcher fixture owns that name in the same cluster)
. "$(dirname "$0")/lib.sh"
DB=${1:-gbrain_0h}
L=$D/logs/0h; mkdir -p "$L"
DK run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -v "$APP":/app -w /app "$BUNIMG" bun install --frozen-lockfile >"$D/logs/bun-install.log" 2>&1 || { echo "bun install rc=$?"; tail -5 "$D/logs/bun-install.log"; }
bash "$(dirname "$0")/00-pg-up-restore.sh" "$DB"
phase "6b 147 -> 145"
q "$DB" -c "update config set value='145' where key='version' and value='147' returning 'version_reset', value"
phase "6c apply-migrations (v0.60)"; t0
rc=0; app "$DB" src/cli.ts apply-migrations --yes --mode off --no-autopilot-install >"$L/migrate.log" 2>&1 || rc=$?
t1 6c_migrate; echo "6c rc=$rc version_after=$(q "$DB" -c "select value from config where key='version'")"
grep -n 'action_required\|shared-skills' "$L/migrate.log" | cut -c1-300 | head -10
phase "0.53.0 dry-run"
rc=0; app "$DB" src/cli.ts apply-migrations --migration 0.53.0 --dry-run --json >"$L/0530-dryrun.json" 2>"$L/0530-dryrun.err" || rc=$?
echo "dryrun rc=$rc bytes=$(wc -c <"$L/0530-dryrun.json")"
echo "DONE"
