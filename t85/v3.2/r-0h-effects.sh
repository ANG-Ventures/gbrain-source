#!/bin/bash
# t85/v3.2/r-0h-effects.sh (rehearsal, ace-media; card t_c36de475 item 2): on the v0.60 clone (r-0h-clone.sh, schema 344,
# 0.53.0 host work left open) measure what the open host work does to search, import (= what the nightly runs per root)
# and doctor, and preview the host action itself (dry-run: writes nothing). Prints counts, codes and statuses only:
# no slug, path or page text of the corpus. Synthetic pages only for the import probe.
. "$(dirname "$0")/lib.sh"
set +e +o pipefail
DB=${1:-gbrain_0h}
L=$D/logs/0h; mkdir -p "$L"
GH=$D/gh-0h; export GH; mkdir -p "$GH"; chmod 777 "$GH"
step() { printf '\n%s ===== %s\n' "$(date -Is)" "$*"; }
cfgsum() { q "$DB" -c "select count(*)||' rows md5 '||md5(string_agg(key||'='||value, ',' order by key)) from config where key like 'shared_skills%' or key like 'sync.%'"; }
srcrow() { q "$DB" -c "select id||' local_path='||coalesce(local_path,'<null>')||' archived='||archived from sources order by id"; }
pages() { q "$DB" -c "select count(*) from pages where deleted_at is null"; }

step "state before"
echo "sources: $(srcrow)"; echo "pages: $(pages)"; echo "shared_skills/sync config: $(cfgsum)"
echo "sync.repo_path set: $(q "$DB" -c "select count(*) from config where key='sync.repo_path'")"
echo "persistence_brain: $(q "$DB" -c "select 'skill_bundles_enabled='||skill_bundles_enabled from persistence_brain" 2>&1 | head -1)"
B0=$(cfgsum)

step "apply-migrations --list --json: the 0.53.0 row"
app "$DB" src/cli.ts apply-migrations --list --json >"$L/list.json" 2>"$L/list.err"; echo "rc=$?"
python3 - "$L/list.json" <<'PY'
import json,sys
t=open(sys.argv[1]).read(); d=json.loads(t[t.find("{"):])
rows=d.get("migrations") or d.get("rows") or []
for r in rows if isinstance(rows,list) else []:
    if r.get("version")=="0.53.0": print("0.53.0 row:", {k:r.get(k) for k in ("version","status")})
print("top-level keys:", sorted(d.keys())[:12]); print("applied_pending_host_work:", d.get("applied_pending_host_work"))
PY

step "search (keyword; no key exists in this rehearsal, so hybrid query is not exercised)"
for w in project meeting; do echo "search '$w': rows $(app "$DB" src/cli.ts search "$w" --json 2>/dev/null | nrows)"; done

step "import (what the nightly runs per root): a synthetic root of 3 files into source default, --no-embed"
SR=$D/0h-root/t85-0h-probe; rm -rf "$D/0h-root"; mkdir -p "$SR"; chmod -R 755 "$D/0h-root"
for i in 1 2 3; do printf -- '---\ntitle: t85 0h probe %s\n---\n\nzzt85probe%s synthetic page for the 0h import probe\n' "$i" "$i" >"$SR/probe$i.md"; done
chmod 644 "$SR"/*.md
P0=$(pages)
XARGS="-v $D/0h-root:$D/0h-root:ro" app "$DB" src/cli.ts import "$SR" --no-embed >"$L/import.out" 2>"$L/import.err"; rc=$?
echo "import rc=$rc pages $P0 -> $(pages); last stdout line: $(tail -1 "$L/import.out" | cut -c1-200)"
grep -i -m3 'shared\|migration\|refus' "$L/import.err" | cut -c1-240
echo "search 'zzt85probe2' (a token only the probe has): rows $(app "$DB" src/cli.ts search zzt85probe2 --json 2>/dev/null | nrows)"

step "doctor --json: the migration checks"
app "$DB" src/cli.ts doctor --json >"$L/doctor.json" 2>"$L/doctor.err"; echo "doctor rc=$?"
python3 - "$L/doctor.json" <<'PY'
import json,sys
t=open(sys.argv[1]).read()
try: d=json.loads(t[t.find("{"):])
except Exception as e: print("doctor json unreadable:", e); sys.exit()
checks=d.get("checks") or []
for c in checks:
    blob=json.dumps(c)
    if "migration" in c.get("name","") or "shared" in c.get("name","") or "0.53.0" in blob:
        det=c.get("details") or {}
        print(f"check {c.get('name')}: {c.get('status')} code={det.get('code')} | {str(c.get('message'))[:300]}")
print("overall:", d.get("status"), "checks:", len(checks))
PY

step "the host action, previewed (dry-run): --export-db-only --content-root <absent path> --export-source default"
app "$DB" src/cli.ts apply-migrations --migration 0.53.0 --export-db-only --content-root /tmp/t85-0h-export-absent --export-source default --dry-run --json >"$L/export-preview.json" 2>"$L/export-preview.err"; echo "rc=$?"
python3 - "$L/export-preview.json" <<'PY'
import json,sys,collections
t=open(sys.argv[1]).read()
try: d=json.loads(t[t.find("{"):])
except Exception as e: print("unreadable:", e, t[:300]); sys.exit()
def find(o):
    if isinstance(o,dict):
        if "files" in o and "pages" in o and "stage" in o: return o
        for v in o.values():
            r=find(v)
            if r: return r
    if isinstance(o,list):
        for v in o:
            r=find(v)
            if r: return r
r=find(d)
if not r: print("no receipt found; keys:", list(d.keys())[:10]); sys.exit()
print({k:r.get(k) for k in ("status","stage","database_retained","backup","validation","pages")})
print("files:", len(r.get("files") or {}), " conflicts:", len(r.get("conflicts") or []))
print("conflict reasons (first 60 chars, counted):", collections.Counter((c.get("reason") or "")[:60] for c in r.get("conflicts") or []).most_common(5))
print("pending_actions:", r.get("pending_actions"))
PY
echo "shared_skills/sync config after the preview: $(cfgsum) (before: $B0)"
echo DONE
