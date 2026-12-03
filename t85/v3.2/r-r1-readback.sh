#!/bin/bash
# t85/v3.2/r-r1-readback.sh (rehearsal, ace-media): RUNBOOK R1's closing readbacks on blue after rollback.sh, with
# today's v0.48 build (OLD 7969d968): search returns rows; a put and its delete both rc 0; the probe is gone.
. "$(dirname "$0")/lib.sh"
set +e +o pipefail
echo "blue: $(q gbrain -c "select 'version', value from config where key='version'") fence_objects $(q gbrain -c "select count(*) from pg_proc where proname like 't85_fence%'")"
echo "v048 search rows $(APP=$APP048 AS=gbrain app gbrain src/cli.ts search 'incident review prism' --limit 5 --json 2>/dev/null | nrows)"
rc=0; printf -- '---\ntitle: t85 v3.2 R1 probe\n---\n\nsynthetic probe page (rehearsal only).\n' | APP=$APP048 AS=gbrain appi gbrain src/cli.ts put t85-probe/v32-r1 >/dev/null 2>&1 || rc=$?; echo "v048 put rc=$rc"
rc=0; APP=$APP048 AS=gbrain app gbrain src/cli.ts delete t85-probe/v32-r1 >/dev/null 2>&1 || rc=$?; echo "v048 delete rc=$rc"
echo "probe pages live: $(q gbrain -c "select count(*) from pages where slug like 't85-probe/%' and deleted_at is null")"
