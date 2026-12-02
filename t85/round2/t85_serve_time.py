#!/usr/bin/env python3
"""t_85e7b5f0: cutover timing proxy. Start the v0.60 server (`gbrain serve`, stdio MCP) against copy E with NO
embedding key, send initialize + tools/call search, and time launch -> first search response. No metered call can
happen: no provider key exists in this environment, so search runs its keyword arm only.
usage: t85_serve_time.py <query-file> [runs]"""
import json, subprocess, sys, time
S = '/srv/ci/scratch/t_85e7b5f0'
U = [l for l in open(f'{S}/t85_mitig.sh') if l.startswith("U='")][0].strip()[3:-1]
q = open(sys.argv[1]).read().strip()[:2000]
runs = int(sys.argv[2]) if len(sys.argv) > 2 else 3
cmd = ['sudo', '-n', 'docker', 'run', '--rm', '-i', '--network', 't85-int', '-u', '1000:1000', '-e', 'HOME=/tmp',
       '-e', 'GBRAIN_HOME=/gh', '-e', f'DATABASE_URL={U}', '-v', f'{S}/new:/app:ro', '-v', f'{S}/gh-new:/gh', '-w', '/app',
       'oven/bun:1.4.4-debian', 'bun', 'src/cli.ts', 'serve']
msgs = [
    {"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-03-26", "capabilities": {},
     "clientInfo": {"name": "t85-cutover-probe", "version": "1"}}},
    {"jsonrpc": "2.0", "method": "notifications/initialized"},
    {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "search", "arguments": {"query": q, "limit": 5}}},
]
for i in range(runs):
    t0 = time.time()
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    for m in msgs:
        p.stdin.write(json.dumps(m) + '\n'); p.stdin.flush()
    t_init = resp = None
    deadline = t0 + 180
    while time.time() < deadline:
        line = p.stdout.readline()
        if not line: break
        try: d = json.loads(line)
        except ValueError: continue
        if d.get('id') == 0 and t_init is None: t_init = time.time() - t0
        if d.get('id') == 1: resp = d; break
    t_search = time.time() - t0
    p.kill(); p.wait()
    rows = None
    if resp:
        c = (resp.get('result') or {}).get('content') or []
        try: body = json.loads(c[0]['text']) if c else None
        except (ValueError, KeyError): body = None
        rows = len(body) if isinstance(body, list) else type(body).__name__
    print(json.dumps({"run": i + 1, "initialize_s": round(t_init or -1, 2), "first_search_s": round(t_search, 2),
                      "responded": resp is not None, "is_error": (resp or {}).get('result', {}).get('isError'), "rows": rows}))
