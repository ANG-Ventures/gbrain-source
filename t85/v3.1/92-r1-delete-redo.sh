#!/bin/bash
# t85/v3.1/92-r1-delete-redo.sh: the R1 drill's v0.48 delete of its probe page ran with v0.60's `--force` flag, which
# v0.48 does not take (rc=1, page left on blue). Redo it on blue (now gbrain_v048, closed after the forward rename):
# open it, fence off (as after R1), v0.48 `delete <slug>`, read back, fence on again (blue stays fenced and closed as on
# live after the cutover), close it. Rehearsal only.
. "$(dirname "$0")/lib.sh"
qo postgres -c "alter database gbrain_v048 with allow_connections true" >/dev/null
qo gbrain_v048 -c "select 'blue_fence_off', t85_fence_off()"
rc=0; out=$(APP=$APP048 AS=gbrain app gbrain_v048 src/cli.ts delete t85-probe/r1-unfenced 2>&1) || rc=$?
echo "v048 delete (no --force) rc=$rc $(printf '%s' "$out" | grep -i -E 'error|denied|fence' | head -1 | cut -c1-120)"
qo gbrain_v048 -c "select 'r1_probe_pages_live', count(*) from pages where slug like 't85-probe/%' and deleted_at is null"
qo gbrain_v048 -c "select 'blue_refenced', t85_fence_on('$CARD')"
qo postgres -c "alter database gbrain_v048 with allow_connections false" -c "select 'gbrain_v048_allowconn', datallowconn from pg_database where datname='gbrain_v048'"
