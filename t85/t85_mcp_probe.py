#!/usr/bin/env python3
"""t_85e7b5f0: exercise the MCP `search` tool over stdio the way the mem0 prefetch does (tools/call search
{query, limit}) and print the shape of result.content[0].text. usage: t85_mcp_probe.py <old|new> <port> <query-file>"""
import json, subprocess, sys, os, time
ver, port, qf = sys.argv[1], sys.argv[2], sys.argv[3]
S = '/srv/ci/scratch/t_85e7b5f0'
img = 'oven/bun:1.3.10-debian' if ver == 'old' else 'oven/bun:1.4.4-debian'
url = f'postgresql://gbrain:t85scratch@127.0.0.1:{port}/gbrain'
q = open(qf).read().strip()
msgs = [
    {"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "t85-probe", "version": "1"}}},
    {"jsonrpc": "2.0", "method": "notifications/initialized"},
    {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "search", "arguments": {"query": q, "limit": 5}}},
]
cmd = ['docker', 'run', '--rm', '-i', '--network', 'host', '-u', f'{os.getuid()}:{os.getgid()}', '-e', 'HOME=/tmp', '-e', 'GBRAIN_HOME=/gh',
       '-e', f'DATABASE_URL={url}', '-v', f'{S}/{ver}:/app:ro', '-v', f'{S}/gh-{ver}:/gh', '-v', f'{S}/sec:/sec', '-w', '/app', img,
       'bash', '-c', 'export OPENAI_API_KEY="$(cat /sec/openai-key)"; exec bun src/cli.ts serve']
p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
for m in msgs:
    p.stdin.write(json.dumps(m) + '\n'); p.stdin.flush(); time.sleep(0.5)
resp = None
deadline = time.time() + 120
while time.time() < deadline:
    line = p.stdout.readline()
    if not line: break
    try: d = json.loads(line)
    except ValueError: continue
    if d.get('id') == 1: resp = d; break
p.kill()
if not resp: print('NO RESPONSE'); sys.exit(1)
r = resp.get('result', {})
c = r.get('content') or []
text = c[0].get('text', '') if c else ''
try: body = json.loads(text)
except ValueError: body = None
print('isError', r.get('isError'), 'content_items', len(c), 'text_json_type', type(body).__name__,
      'rows' if isinstance(body, list) else 'keys', (len(body) if isinstance(body, list) else (list(body)[:12] if isinstance(body, dict) else text[:200])))
if isinstance(body, list) and body:
    print('row keys', sorted(body[0])[:20]); print('scores', [round(float(x.get('score', 0)), 4) for x in body])
m=(r.get('_meta') or {}).get('retrieval') or {}; print('_meta.retrieval', json.dumps({k: v for k, v in m.items() if k not in ('query',)}, default=str)[:3000])
