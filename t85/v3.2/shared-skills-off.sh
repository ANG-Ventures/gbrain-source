#!/usr/bin/env bash
# t85/v3.2/shared-skills-off.sh: RUNBOOK v3.2 step 6c, the operator's 0h ruling (card t_6c89c371): the default source
# is opted OUT of shared-skills adoption on green. One DB write (sources.config.shared_skills=false on green only).
#
#   shared-skills-off.sh off      assert the database, then `gbrain sources shared-skills default off`, then read back
#   shared-skills-off.sh on       the undo: the same assertion, then `... default on` (deletes the key)
#   shared-skills-off.sh status   the same assertion, then `... default status --json` (read only)
#
# Before anything runs (inside the one-off container, db-assert.ts): the database is gbrain_v060 by current_database()
# AND its OID is GREEN_OID from the receipt, named ONLY by GBRAIN_DATABASE_URL (DATABASE_URL unset), as embed-preflight
# does. A refused assertion runs nothing. The container is G060's (the M image, no key, GBRAIN_HOME a tmp dir).
#
# Rehearsal (ace-media): T85_REHEARSAL=1 with OPT_IMAGE/OPT_NET/OPT_DBHOST/OPT_XARGS/PW_FILE (the app mounted at /app).
. "$(dirname "$0")/w-lib.sh"
V32=$(cd "$(dirname "$0")" && pwd)
: "${OPT_DB:=gbrain_v060}"
: "${OPT_SOURCE:=default}"
if [ "${T85_REHEARSAL:-0}" = 1 ]; then
  : "${OPT_IMAGE:?rehearsal needs OPT_IMAGE}"; : "${OPT_NET:?}"; : "${OPT_DBHOST:?}"; : "${PW_FILE:?}"
else
  : "${OPT_IMAGE:=gbrain-server:$(need M | cut -c1-12)-arm64}"
  : "${OPT_NET:=gbrain_default}"
  : "${OPT_DBHOST:=postgres}"
  : "${PW_FILE:=$STACK/secrets/pg-password}"
fi
: "${OPT_XARGS:=}"
# the GBRAIN_HOME step 6c runs in (both apply-migrations AND this script): gbrain keeps its upgrade-migration ledger
# there (migrations/completed.jsonl), and step 14's `apply-migrations --list` reads it. G060 mounts the same dir.
: "${OPT_HOME:=$W/gh060}"
mkdir -p "$OPT_HOME"; chmod 777 "$OPT_HOME"
case ${1:-} in
off|on) ACT=$1 ;;
status) ACT=status ;;
*) sed -n '2,13p' "$0"; exit 64 ;;
esac
GREEN=$(need GREEN_OID)
INNER='set -e; unset DATABASE_URL; mkdir -p /tmp/gh
P=$(bun -e "process.stdout.write(encodeURIComponent(require(\"fs\").readFileSync(\"/run/secrets/pg-password\",\"utf8\").trim()))")
export GBRAIN_DATABASE_URL="postgresql://gbrain:$P@'"$OPT_DBHOST"':5432/${EXPECT_DB}?sslmode=disable"
cd /app; bun /v32/db-assert.ts
if [ "$ACT" != status ]; then bun src/cli.ts sources shared-skills "$SRC" "$ACT"; fi
echo STATUS_JSON_BEGIN; bun src/cli.ts sources shared-skills "$SRC" status --json
echo; echo OPTOUT_DONE'
say "shared-skills: $ACT source=$OPT_SOURCE db=$OPT_DB oid=$GREEN"
# shellcheck disable=SC2086
out=$(docker run --rm --network "$OPT_NET" --entrypoint sh $OPT_XARGS -e GBRAIN_HOME=/tmp/gh -e GBRAIN_TELEMETRY=off \
  -e EXPECT_DB="$OPT_DB" -e EXPECT_OID="$GREEN" -e ACT="$ACT" -e SRC="$OPT_SOURCE" \
  -v "$OPT_HOME:/tmp/gh" -v "$PW_FILE:/run/secrets/pg-password:ro" -v "$V32:/v32:ro" "$OPT_IMAGE" -c "$INNER" 2>&1) || true
printf '%s\n' "$out" | tee -a "$W/window.log"
printf '%s\n' "$out" | grep -qx 'DBASSERT=ok' || die "shared-skills: database assertion refused (nothing written)"
printf '%s\n' "$out" | grep -qx OPTOUT_DONE || die "shared-skills: $ACT failed (see above)"
want=any; [ "$ACT" = off ] && want=false; [ "$ACT" = on ] && want=null
got=$(printf '%s\n' "$out" | python3 -c 'import json,sys
t=sys.stdin.read(); a=t.index("STATUS_JSON_BEGIN\n")+18; b=t.index("\nOPTOUT_DONE")
s=t[a:b]; d=json.loads(s[s.find("{"):]); d=d.get("data",d) if isinstance(d.get("data"),dict) else d
print(json.dumps(d["configured"]))') || die "shared-skills: cannot read configured from the status JSON"
[ "$want" = any ] || [ "$got" = "$want" ] || die "shared-skills: readback configured=$got, expected $want"
[ "$ACT" = status ] || wset SHARED_SKILLS_DEFAULT "$ACT"
say "SHARED_SKILLS=$ACT source=$OPT_SOURCE configured=$got"
