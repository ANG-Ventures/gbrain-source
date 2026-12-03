#!/usr/bin/env python3
# t85/v3.1/61-serve-soak.py: RUNBOOK v3.1 step 10 acceptance, item b of the card: v0.60 `serve` (stdio) and
# `serve --http` AS THE OWNER (gbrain, OID 10) on a FENCED database. Both servers are started, left idle IDLE_S seconds,
# then asked N searches each (MCP over stdio, MCP over HTTP), /health read before and after; both must still be running
# at the end. Every statement the fence refused in that interval is read from the postgres log (log_min_error_statement
# = error puts the STATEMENT under each ERROR) and grouped; the servers' own logs are scanned for errors/exits.
# Prints aggregates and statement SHAPES only (literals masked), never row text.
# SIDE=048 runs the v0.48 build (APP048, token-048) instead of v0.60.
# Usage: [SIDE=060|048] 61-serve-soak.py <db> [idle_s=600] [n_searches=10 per transport]
import json, os, re, subprocess, sys, time, collections
db = sys.argv[1]; IDLE = int(sys.argv[2]) if len(sys.argv) > 2 else 600; N = int(sys.argv[3]) if len(sys.argv) > 3 else 10
D, PG, APP, BUN, CARD = (os.environ[k] for k in ("D", "PG", "APP", "BUNIMG", "CARD"))
SIDE = os.environ.get("SIDE", "060")
if SIDE == "048": APP = os.environ["APP048"]
DK = ["sudo", "-n", "docker"]
uid = f"{os.getuid()}:{os.getgid()}"
H = f"{CARD}-soak-http"
def ts(): return time.strftime("%Y-%m-%dT%H:%M:%S%z")
def run(args, **kw): return subprocess.run(DK + args, capture_output=True, text=True, **kw)
base = ["--pull=never", "--network", f"container:{PG}", "-u", uid, "-e", "HOME=/tmp", "-e", "GBRAIN_HOME=/gh",
        "-e", f"DATABASE_URL=postgresql://gbrain@127.0.0.1:5432/{db}?sslmode=disable", "-e", "GBRAIN_TELEMETRY=off",
        "-v", f"{APP}:/app:ro", "-v", f"{D}/gh:/gh", "-w", "/app", BUN, "bun", "src/cli.ts"]
def health():
    r = run(["run", "--rm", "--pull=never", "--network", f"container:{PG}", BUN, "bun", "-e",
             'fetch("http://127.0.0.1:8199/health").then(async r=>console.log(r.status)).catch(e=>console.log("ERR",e.message))'])
    return r.stdout.strip()
since = run(["exec", PG, "date", "-u", "+%Y-%m-%dT%H:%M:%SZ"]).stdout.strip()  # Z: docker reads a bare time as LOCAL
t_start = time.time()
print(f"{ts()} soak start side=v{SIDE} db={db} idle_s={IDLE} searches_per_transport={N} pg_log_since={since}", flush=True)
run(["rm", "-f", H])
r = run(["run", "-d", "--name", H] + base + ["serve", "--http", "--port", "8199", "--bind", "127.0.0.1"])
print(f"http serve container started rc={r.returncode}", flush=True)
errf = open(f"{D}/logs/61-soak-stdio.err", "w")
stdio = subprocess.Popen(DK + ["run", "--rm", "-i", "--name", f"{CARD}-soak-stdio"] + base + ["serve"],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errf, text=True)
mid = 0
def stdio_call(method, params, notify=False):
    global mid
    m = {"jsonrpc": "2.0", "method": method, "params": params}
    if not notify: mid += 1; m["id"] = mid
    stdio.stdin.write(json.dumps(m) + "\n"); stdio.stdin.flush()
    if notify: return None
    t = time.time() + 180
    while time.time() < t:
        line = stdio.stdout.readline()
        if not line: return {"_exited": stdio.poll()}
        try: d = json.loads(line)
        except ValueError: continue
        if d.get("id") == mid: return d
    return {"_timeout": True}
init = stdio_call("initialize", {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "t85-v3.1-soak", "version": "1"}})
stdio_call("notifications/initialized", {}, notify=True)
print(f"stdio initialize ok={bool(init and init.get('result'))}", flush=True)
h0 = "ERR"
for _ in range(30):
    time.sleep(2); h0 = health()
    if h0.startswith("200"): break
print(f"{ts()} http /health at start: {h0}", flush=True)
# idle, with a liveness read every 60 s
t_idle = time.time()
while time.time() - t_idle < IDLE:
    time.sleep(60)
    hr = run(["inspect", H, "--format", "{{.State.Running}}"]).stdout.strip()
    print(f"{ts()} idle {int(time.time()-t_idle)}s http_running={hr} stdio_running={stdio.poll() is None}", flush=True)
# searches
stdio_rows = []
for i in range(N):
    t = time.time(); d = stdio_call("tools/call", {"name": "search", "arguments": {"query": "incident review prism", "limit": 5}})
    res = (d or {}).get("result", {}); c = res.get("content") or []; txt = c[0].get("text", "") if c else ""
    try: body = json.loads(txt); rows = len(body) if isinstance(body, list) else len(body.get("results", []))
    except Exception: rows = None
    stdio_rows.append(rows)
    print(f"stdio search#{i+1} isError={res.get('isError')} rows={rows} ms={int((time.time()-t)*1000)}"
          + (f" exited={d.get('_exited')}" if d and '_exited' in d else ""), flush=True)
tok_path = f"{D}/sec/token-{SIDE}"
if os.path.exists(tok_path):
    r = run(["run", "--rm", "--pull=never", "--network", f"container:{PG}", "-v", f"{D}/v3:/v3:ro", BUN, "bun",
             "/v3/62-mcp-http.ts", "8199", open(tok_path).read().strip(), str(N)])
    for line in r.stdout.splitlines(): print("http " + line, flush=True)
    if r.returncode: print(f"http client rc={r.returncode} {r.stderr.strip()[:200]}")
else: print(f"http: no token at {tok_path} (63-mint-token.sh), MCP over HTTP not probed")
h1 = health()
hr = run(["inspect", H, "--format", "{{.State.Running}} exit={{.State.ExitCode}}"]).stdout.strip()
print(f"{ts()} end: http /health {h1}; http container running={hr}; stdio serve running={stdio.poll() is None}", flush=True)
# fence refusals in the postgres log over the interval
logs = run(["logs", "--since", since, PG]); text = logs.stdout + logs.stderr
lines = text.splitlines(); refused = collections.Counter(); other_err = collections.Counter()
def shape(s):
    s = re.sub(r"'(?:[^']|'')*'", "'?'", s); s = re.sub(r"\b\d+\b", "N", s); s = re.sub(r"\$\d+", "$N", s)
    return re.sub(r"\s+", " ", s).strip()[:300]
for i, l in enumerate(lines):
    m = re.search(r"ERROR:\s+(.*)", l)
    if not m: continue
    msg = m.group(1); stmt = ""
    for j in range(i + 1, min(i + 4, len(lines))):
        sm = re.search(r"STATEMENT:\s+(.*)", lines[j])
        if sm:
            stmt = sm.group(1); k = j + 1
            while k < len(lines) and lines[k].startswith("\t") and len(stmt) < 600: stmt += " " + lines[k].strip(); k += 1
            break
    if "maintenance fence" in msg:
        what = re.search(r"\): (.*?) refused", msg); refused[(what.group(1) if what else msg[:80], shape(stmt))] += 1
    else: other_err[(shape(msg)[:120], shape(stmt)[:120])] += 1
print(f"fence_refusals_total {sum(refused.values())} distinct {len(refused)}")
for (what, st), n in refused.most_common(): print(f"  REFUSED x{n}  [{what}]  {st}")
print(f"other_pg_errors_total {sum(other_err.values())} distinct {len(other_err)}")
for (msg, st), n in other_err.most_common(): print(f"  ERROR x{n}  {msg}  ||  {st}")
# server-side logs: errors, exits
hl = run(["logs", H]); hlog = (hl.stdout + hl.stderr).splitlines()
stdio.stdin.close()
try: stdio.wait(timeout=20)
except subprocess.TimeoutExpired: stdio.kill()
errf.close(); slog = open(f"{D}/logs/61-soak-stdio.err").read().splitlines()
open(f"{D}/logs/61-soak-http.log", "w").write("\n".join(hlog))
for name, L in (("http", hlog), ("stdio", slog)):
    bad = [l for l in L if re.search(r"error|denied|fence|fatal|exit", l, re.I)]
    c = collections.Counter(shape(re.sub(r"^\S+\s+", "", l))[:160] for l in bad)
    print(f"{name}_server_log lines={len(L)} error_like={len(bad)} distinct={len(c)}")
    for s, n in c.most_common(12): print(f"  x{n}  {s}")
run(["rm", "-f", H])
print(f"{ts()} soak done wall {int(time.time()-t_start)}s")
