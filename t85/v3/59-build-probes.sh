#!/bin/bash
# t85/v3/59-build-probes.sh: the real build of a side, AS THE APPLICATION ROLE (the name `gbrain`), on a database:
# CLI search (rows), CLI put (must be refused while fenced), and an MCP `search` over stdio `serve` (the mem0 prefetch's
# call: tools/call search {query, limit}). No key: keyword arm. Usage: 59-build-probes.sh <db> <048|060> [expect=refused|ok]
. "$(dirname "$0")/lib.sh"
db=$1; side=$2; expect=${3:-refused}
[ "$side" = 048 ] && export APP=$APP048
export AS=gbrain
n=$(app "$db" src/cli.ts search "incident review prism" --limit 5 --json 2>/dev/null | nrows)
echo "v$side cli search rows (as app role): $n"
rc=0; out=$(printf -- '---\ntitle: t85 v3 probe\n---\n\nsynthetic probe page (rehearsal only).\n' | appi "$db" src/cli.ts put "t85-probe/v$side-put" 2>&1) || rc=$?
echo "v$side cli put rc=$rc ($expect expected) $(printf '%s' "$out" | grep -o -E '(permission denied[^"]{0,60}|gbrain maintenance fence[^,]{0,60})' | head -1)"
python3 - "$db" "$side" <<'PY'
import json, os, subprocess, sys, time
db, side = sys.argv[1], sys.argv[2]
D=os.environ.get("D"); PG=os.environ.get("PG"); APP=os.environ.get("APP"); BUN=os.environ.get("BUNIMG")
cmd=["sudo","-n","docker","run","--rm","-i","--pull=never","--network",f"container:{PG}","-u",f"{os.getuid()}:{os.getgid()}",
     "-e","HOME=/tmp","-e","GBRAIN_HOME=/gh","-e",f"DATABASE_URL=postgresql://gbrain@127.0.0.1:5432/{db}?sslmode=disable",
     "-e","GBRAIN_TELEMETRY=off","-v",f"{APP}:/app:ro","-v",f"{D}/gh:/gh","-w","/app",BUN,"bun","src/cli.ts","serve"]
msgs=[{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"t85-v3","version":"1"}}},
      {"jsonrpc":"2.0","method":"notifications/initialized"},
      {"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search","arguments":{"query":"incident review prism","limit":5}}}]
p=subprocess.Popen(cmd,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True)
for m in msgs: p.stdin.write(json.dumps(m)+"\n"); p.stdin.flush(); time.sleep(0.5)
resp=None; t=time.time()+180
while time.time()<t:
    line=p.stdout.readline()
    if not line: break
    try: d=json.loads(line)
    except ValueError: continue
    if d.get("id")==1: resp=d; break
p.kill()
if not resp: print(f"v{side} mcp search: NO RESPONSE"); sys.exit(0)
r=resp.get("result",{}); c=r.get("content") or []
txt=c[0].get("text","") if c else ""
try: body=json.loads(txt)
except ValueError: body=None
rows=len(body) if isinstance(body,list) else (len(body.get("results",[])) if isinstance(body,dict) else None)
print(f"v{side} mcp search (as app role): isError={r.get('isError')} rows={rows}")
PY
qo "$db" -c "select 'probe_pages_left', count(*) from pages where slug like 't85-probe/%'"
