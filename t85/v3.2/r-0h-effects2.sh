#!/bin/bash
# t85/v3.2/r-0h-effects2.sh (rehearsal, ace-media; card t_c36de475 item 2), on the clone r-0h-clone.sh built, with the
# GBRAIN_HOME that ran its apply-migrations ($D/gh: the host-side migration ledger lives there, as on the live server's
# GBRAIN_HOME volume). Counts, codes and statuses only: no corpus slug, path or text.
#   A  --list / doctor / the 0.53.0 dry-run as the server's home sees them
#   B  the zero-row keyword searches of r-0h-effects.sh: tsvector match counts (is it the migration, or the word?)
#   C  the host action's preview again with this home (export-db-only, dry-run)
#   D  the alternative the code names for a source that should not take shared skills: `sources shared-skills default
#      off` (a DB config write on this CLONE), then `apply-migrations --yes`, then the dry-run and --list again
. "$(dirname "$0")/lib.sh"
set +e +o pipefail
DB=${1:-gbrain_0h}
L=$D/logs/0h; mkdir -p "$L"; export GH=$D/gh
step() { printf '\n%s ===== %s\n' "$(date -Is)" "$*"; }
J() { python3 -c 'import json,sys; t=open(sys.argv[1]).read(); d=json.loads(t[t.find("{"):]); exec(sys.argv[2])' "$@"; }
cfgsum() { q "$DB" -c "select count(*)||' rows md5 '||md5(string_agg(key||'='||value, ',' order by key)) from config"; }
srcsum() { q "$DB" -c "select md5(string_agg(id||coalesce(local_path,'')||config::text, ',' order by id)) from sources"; }

step "A1 --list --json (home $GH)"
app "$DB" src/cli.ts apply-migrations --list --json >"$L/list2.json" 2>/dev/null; echo "rc=$?"
J "$L/list2.json" 'print("0.53.0:", [m.get("status") for m in d["migrations"] if m.get("version")=="0.53.0"], "| needs_action", d.get("needs_action"), "| plan non-empty:", {k:v for k,v in d["plan"].items() if v})'
step "A2 doctor --json: checks that name 0.53.0 / host work / shared skills migration"
app "$DB" src/cli.ts doctor --json >"$L/doctor2.json" 2>/dev/null; echo "rc=$?"
J "$L/doctor2.json" '
for c in d.get("checks") or []:
    b=json.dumps(c)
    if "0.53.0" in b or "host_work" in b or c.get("name")=="minions_migration":
        print(c.get("name"), c.get("status"), (c.get("details") or {}).get("code"), "|", str(c.get("message"))[:420])
print("overall", d.get("status"))'

step "B keyword search: tsvector matches for the two words that returned 0 rows, and one control"
for w in project meeting; do
  echo "word '$w': pages matching search_vector $(q "$DB" -c "select count(*) from pages where search_vector @@ plainto_tsquery('english','$w')" 2>&1 | tail -1); chunks matching $(q "$DB" -c "select count(*) from content_chunks where search_vector @@ plainto_tsquery('english','$w')" 2>&1 | tail -1); search rows $(app "$DB" src/cli.ts search "$w" --json 2>/dev/null | nrows)"
done
app "$DB" src/cli.ts search project --json >"$L/search-project.json" 2>"$L/search-project.err"; echo "search 'project' rc=$? stderr lines: $(grep -c . "$L/search-project.err")"
grep -v '^\[gbrain phase\]' "$L/search-project.err" | grep -i -m4 'search\|keyword\|embed\|no result\|warn\|error' | cut -c1-240

step "C the host action's preview (export-db-only, dry-run) with this home"
app "$DB" src/cli.ts apply-migrations --migration 0.53.0 --export-db-only --content-root /tmp/t85-0h-export-absent --export-source default --dry-run --json >"$L/export-preview2.json" 2>/dev/null; echo "rc=$?"
J "$L/export-preview2.json" 'print({k:d.get(k) for k in ("status","code")}); print("message:", d.get("message")); print("previews:", json.dumps(d.get("previews"))[:400])'

step "D opt-out probe on the clone: sources shared-skills default off -> apply-migrations --yes -> dry-run, --list"
C0=$(cfgsum); S0=$(srcsum)
app "$DB" src/cli.ts sources shared-skills default status --json >"$L/optout-status-before.json" 2>/dev/null
J "$L/optout-status-before.json" 'print("status before:", {k:d.get(k) for k in ("configured","effective","policy","mode") if k in d} or list(d.keys()))'
app "$DB" src/cli.ts sources shared-skills default off >"$L/optout-off.out" 2>&1; echo "off rc=$? | $(head -1 "$L/optout-off.out" | cut -c1-200)"
echo "config table changed: $( [ "$(cfgsum)" = "$C0" ] && echo no || echo yes); sources rows changed: $( [ "$(srcsum)" = "$S0" ] && echo no || echo yes)"
ls -la "$GH/.gbrain" | awk 'NR>1{print "  home entry:", $NF, $6, $7, $8}'
app "$DB" src/cli.ts apply-migrations --yes --mode off --no-autopilot-install >"$L/migrate-after-optout.log" 2>&1; rc=$?
echo "apply-migrations --yes rc=$rc; shared-skills lines:"; grep -n 'shared-skills\|action_required' "$L/migrate-after-optout.log" | cut -c1-300 | head -5
echo "schema-replay-check on that log (no ACCEPT_6C): $(bash "$(dirname "$0")/schema-replay-check.sh" "$L/migrate-after-optout.log" $rc 2>&1 | tail -1)"
app "$DB" src/cli.ts apply-migrations --migration 0.53.0 --dry-run --json >"$L/0530-dryrun-after-optout.json" 2>/dev/null; echo "dry-run rc=$?"
J "$L/0530-dryrun-after-optout.json" '
p=(d.get("previews") or [{}])[0].get("preview") or {}
print("preview status:", p.get("status")); [print(" source", s.get("source_id"), s.get("status"), [(st.get("stage"), st.get("status"), (st.get("reason") or "")[:90]) for st in s.get("stages",[])]) for s in p.get("sources",[])]
print("plan applied_pending_host_work:", d["plan"].get("applied_pending_host_work"))'
app "$DB" src/cli.ts apply-migrations --list --json >"$L/list3.json" 2>/dev/null
J "$L/list3.json" 'print("--list 0.53.0:", [m.get("status") for m in d["migrations"] if m.get("version")=="0.53.0"])'
app "$DB" src/cli.ts doctor --json >"$L/doctor3.json" 2>/dev/null
J "$L/doctor3.json" '
n=[c.get("name")+":"+c.get("status") for c in d.get("checks") or [] if "0.53.0" in json.dumps(c) or c.get("name")=="minions_migration"]; print("doctor 0.53.0 checks after opt-out:", n or "none")'
echo "search probe still found: rows $(app "$DB" src/cli.ts search zzt85probe2 --json 2>/dev/null | nrows)"
echo DONE
