#!/bin/bash
# t85/v3.1/59-build-probes.sh: the real build of a side AS THE APPLICATION (`gbrain`, OID 10, the owner: v3.1 has no
# role rename), on a database: CLI search (rows), CLI put (must be refused by the fence while fenced), an MCP `search`
# over stdio `serve` (tools/call search {query, limit}), and the HTTP server (`serve --http`, what the live stack runs):
# /health, plus MCP-over-HTTP search with a token minted by 63-mint-token.sh when $D/sec/token-<side> exists.
# No key: keyword arm. Usage: 59-build-probes.sh <db> <048|060> [expect=refused|ok]
. "$(dirname "$0")/lib.sh"
db=$1; side=$2; expect=${3:-refused}
[ "$side" = 048 ] && export APP=$APP048
export AS=gbrain
n=$(app "$db" src/cli.ts search "incident review prism" --limit 5 --json 2>/dev/null | nrows)
echo "v$side cli search rows (as app): $n"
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
errf=open(f"{D}/logs/59-serve-{side}.err","w")
p=subprocess.Popen(cmd,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=errf,text=True)
try:
    for m in msgs: p.stdin.write(json.dumps(m)+"\n"); p.stdin.flush(); time.sleep(1.0)
except BrokenPipeError:
    p.wait(); errf.close()
    tail=[l.strip()[:160] for l in open(f"{D}/logs/59-serve-{side}.err") if l.strip()][-4:]
    print(f"v{side} mcp search: serve exited early rc={p.returncode}; stderr tail: {tail}"); sys.exit(0)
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
print(f"v{side} mcp search (as app): isError={r.get('isError')} rows={rows}")
PY
# the HTTP server the live stack runs (serve --http), as the application: up, /health answers, MCP over HTTP searches
if true; then
  H=$CARD-http-probe; DK rm -f "$H" >/dev/null 2>&1 || true
  DK run -d --name "$H" --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" -e HOME=/tmp -e GBRAIN_HOME=/gh \
    -e "DATABASE_URL=postgresql://gbrain@127.0.0.1:5432/$db?sslmode=disable" -e GBRAIN_TELEMETRY=off -v "$APP":/app:ro \
    -v "$D/gh":/gh -w /app "$BUNIMG" bun src/cli.ts serve --http --port 8199 --bind 127.0.0.1 >/dev/null
  h=ERR; for _ in $(seq 30); do sleep 2
    h=$(DK run --rm --pull=never --network "container:$PG" "$BUNIMG" bun -e 'fetch("http://127.0.0.1:8199/health").then(async r=>console.log(r.status, (await r.text()).slice(0,120))).catch(e=>console.log("ERR",e.message))' 2>/dev/null)
    case $h in 200*) break;; esac; done
  echo "v$side http serve /health (as app): $h; running=$(DK inspect "$H" --format '{{.State.Running}}')"
  if [ -s "$D/sec/token-$side" ]; then
    DK run --rm --pull=never --network "container:$PG" -v "$D/v3":/v3:ro "$BUNIMG" bun /v3/62-mcp-http.ts 8199 "$(cat "$D/sec/token-$side")" 1 \
      | sed "s/^/v$side mcp-over-http (as app): /"
  else echo "v$side mcp-over-http: no token minted for this side"; fi
  DK logs "$H" 2>&1 | { grep -i -E 'error|denied|fatal' || true; } | cut -c1-160 | head -3
  DK rm -f "$H" >/dev/null
fi
qo "$db" -c "select 'probe_pages_left', count(*) from pages where slug like 't85-probe/%'"
