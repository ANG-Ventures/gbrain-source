#!/bin/bash
# t85/v3.1/50b-refence.sh: reload 50-fence.sql on a fenced database (fence off, reload, fence on). In the live runbook
# this never runs: step 3 loads the final 50-fence.sql on blue and green inherits it through the snapshot. A rehearsal
# tool for changing the allowlist on an already-fenced database. Usage: 50b-refence.sh <db>
. "$(dirname "$0")/lib.sh"
db=$1; V3=$(dirname "$0")
echo "fence_off $(qo "$db" -c "select t85_fence_off()")"
qo "$db" -f /dev/stdin <"$V3/50-fence.sql" >/dev/null && echo "fence_functions_reloaded yes"
echo "fence_on $(qo "$db" -c "select t85_fence_on('$CARD')")"; echo "fence_status $(qo "$db" -c "select * from t85_fence_status()")"
