#!/bin/bash
# t85/v3.2/r-6c-optout.sh (rehearsal, ace-media; card t_6c89c371): RUNBOOK v3.2 step 6c with the operator's 0h ruling,
# on a clone at schema 147 of the pre-upgrade dump (gbrain_v060 = a template copy of the restored gbrain_base).
#   r-6c-optout.sh long    6b 147->145; apply-migrations (log 1); shared-skills-off.sh off; apply-migrations (log 2);
#                          schema-replay-check.sh on log 2 with NO ACCEPT_6C; the two step-14 readbacks
#   r-6c-optout.sh short   6b 147->145; shared-skills-off.sh off on the 145 schema; apply-migrations (one log); check
# Every gbrain CLI call gets a NEW empty GBRAIN_HOME, as G060 does on live (-e GBRAIN_HOME=/tmp/gh in a --rm container).
# No key, --network none postgres, no live host. Output: counts, statuses and codes only (no corpus text).
. "$(dirname "$0")/lib.sh"
set +e +o pipefail
ORDER=${1:?long|short}
V=$(cd "$(dirname "$0")" && pwd)
DB=gbrain_v060
L=$D/logs/6c-$ORDER; rm -rf "$L"; mkdir -p "$L"
export W=$D/window-$ORDER PGC=$PG T85_DOCKER_SUDO=1 CARD
rm -rf "$W"; mkdir -p "$W"
step() { printf '\n%s ===== %s\n' "$(date -Is)" "$*"; }
J() { python3 -c 'import json,sys; t=open(sys.argv[1]).read(); d=json.loads(t[t.find("{"):]); exec(sys.argv[2])' "$@"; }
n=0; fresh() { n=$((n+1)); GH=$D/gh-$ORDER-$n; rm -rf "$GH"; mkdir -p "$GH"; chmod 777 "$GH"; export GH; }
ver() { q "$DB" -c "select value from config where key='version'"; }
pwf=$D/pw; printf 'x\n' >"$pwf"   # trust auth on the --network none cluster; the script needs a password file
OPT() { T85_REHEARSAL=1 OPT_IMAGE=$BUNIMG OPT_NET="container:$PG" OPT_DBHOST=127.0.0.1 PW_FILE=$pwf \
  OPT_XARGS="--pull=never -u $(id -u):$(id -g) -e HOME=/tmp -v $APP:/app:ro" bash "$V/shared-skills-off.sh" "$@"; }
migrate() {  # migrate <log>: RUNBOOK 6c's apply-migrations, then its rc
  fresh; local rc=0; app "$DB" src/cli.ts apply-migrations --yes --mode off --no-autopilot-install >"$1" 2>&1 || rc=$?
  echo "apply-migrations rc=$rc log=$(basename "$1") lines=$(wc -l <"$1") version_after=$(ver)"
  echo "  shared-skills / action_required lines:"; grep -n 'shared-skills\|action_required' "$1" | cut -c1-260 | sed 's/^/    /'
  RC=$rc
}

step "clone: gbrain_v060 = template copy of gbrain_base (the dump restored at 147)"
q postgres -c "drop database if exists $DB" >/dev/null
q postgres -c "create database $DB template gbrain_base" && echo "version=$(ver) pages=$(q "$DB" -c 'select count(*) from pages')"
echo "BLUE_OID=$(q postgres -c "select oid from pg_database where datname='gbrain_base'")" >"$W/state.env"
bash "$V/preflight.sh" green 2>&1 | tail -1
echo "sources: $(q "$DB" -c "select string_agg(id||' shared_skills='||coalesce(config->>'shared_skills','unset'),', ' order by id) from sources")"

step "6b 147 -> 145"
q "$DB" -c "update config set value='145' where key='version' and value='147' returning 'version_reset', value"

if [ "$ORDER" = long ]; then
  step "6c.1 apply-migrations on green (log 1)"; migrate "$L/6c-1.log"
  echo "check on log 1 (no ACCEPT_6C): $(bash "$V/schema-replay-check.sh" "$L/6c-1.log" $RC 2>&1 | tr '\n' ' ' | cut -c1-400)"
  step "6c.2 refusal check first: a wrong GREEN_OID in the receipt"
  cp "$W/state.env" "$W/state.ok"; echo "GREEN_OID=1" >>"$W/state.env"
  OPT off 2>&1 | grep -E 'DBASSERT|REFUSED|SHARED_SKILLS' ; echo "rc=${PIPESTATUS[0]}"
  echo "default shared_skills after the refused run: $(q "$DB" -c "select coalesce(config->>'shared_skills','unset') from sources where id='default'")"
  cp "$W/state.ok" "$W/state.env"
  step "6c.2 shared-skills-off.sh off (G060 form, DB=gbrain_v060)"
  OPT off 2>&1 | grep -vE '^\s*$' | cut -c1-260; echo "rc=${PIPESTATUS[0]}"
  echo "default shared_skills now: $(q "$DB" -c "select coalesce(config->>'shared_skills','unset') from sources where id='default'")"
  step "6c.3 apply-migrations again (log 2)"; migrate "$L/6c-2.log"
  step "6c.4 schema-replay-check.sh on log 2, NO ACCEPT_6C"
  ( unset ACCEPT_6C; bash "$V/schema-replay-check.sh" "$L/6c-2.log" $RC ); echo "check rc=$?"
else
  step "6c.1 shared-skills-off.sh off on the RESTORED schema (145, before any apply-migrations)"
  OPT off 2>&1 | grep -vE '^\s*$' | cut -c1-260; echo "rc=${PIPESTATUS[0]} version_after=$(ver)"
  echo "default shared_skills now: $(q "$DB" -c "select coalesce(config->>'shared_skills','unset') from sources where id='default'")"
  step "6c.2 apply-migrations (the one log)"; migrate "$L/6c-1.log"
  step "6c.3 schema-replay-check.sh on it, NO ACCEPT_6C"
  ( unset ACCEPT_6C; bash "$V/schema-replay-check.sh" "$L/6c-1.log" $RC ); echo "check rc=$?"
fi

step "step-14 readbacks on green (a fresh GBRAIN_HOME each, as G060)"
fresh; app "$DB" src/cli.ts apply-migrations --list --json >"$L/list.json" 2>/dev/null; echo "--list rc=$?"
J "$L/list.json" 'print("0.53.0:", [m.get("status") for m in d["migrations"] if m.get("version")=="0.53.0"], "| not applied:", sorted({m.get("status") for m in d["migrations"]} - {"applied"}) or "none")'
fresh; app "$DB" src/cli.ts doctor --json >"$L/doctor.json" 2>/dev/null; echo "doctor rc=$?"
J "$L/doctor.json" '
hw=[c.get("name")+":"+c.get("status") for c in d.get("checks") or [] if "migration_host_work_pending" in json.dumps(c)]
print("checks carrying migration_host_work_pending:", hw or "none"); print("overall", d.get("status"))'
grep -c migration_host_work_pending "$L/doctor.json" | sed 's/^/migration_host_work_pending occurrences in doctor.json: /'
step "the same two readbacks with the HOME that ran the last apply-migrations (a persistent home, as gbrain-server-1's)"
app "$DB" src/cli.ts apply-migrations --list --json >"$L/list-samehome.json" 2>/dev/null
J "$L/list-samehome.json" 'print("0.53.0:", [m.get("status") for m in d["migrations"] if m.get("version")=="0.53.0"])'
app "$DB" src/cli.ts doctor --json >"$L/doctor-samehome.json" 2>/dev/null
echo "migration_host_work_pending occurrences: $(grep -c migration_host_work_pending "$L/doctor-samehome.json")"

if [ "$ORDER" = long ]; then
  step "undo, then back: shared-skills-off.sh on -> status -> off"
  OPT on 2>&1 | grep -E 'DBASSERT|SHARED_SKILLS|REFUSED'
  echo "default shared_skills after on: $(q "$DB" -c "select coalesce(config->>'shared_skills','unset') from sources where id='default'")"
  OPT off 2>&1 | grep -E 'DBASSERT|SHARED_SKILLS|REFUSED'
fi
echo "receipt:"; grep -E 'GREEN_OID|SHARED_SKILLS' "$W/state.env" | sed 's/^/  /'
echo DONE
