// t85/v3.1/62-mcp-http.ts: an MCP-over-HTTP client for the rehearsal (the transport the live gateways' prefetch uses
// against `serve --http`). Runs in a bun container in the rehearsal postgres container's network namespace.
// Prints one JSON line per call: {"op","status","rows","isError","ms"}. Never prints the token or any row text.
// Usage: bun /v3/62-mcp-http.ts <port> <token> <n_searches> [query]
const [port, token, nArg, queryArg] = process.argv.slice(2);
const base = `http://127.0.0.1:${port}/mcp`;
const n = Number(nArg || '1');
const query = queryArg || 'incident review prism';
let session: string | null = null;
let id = 0;
async function rpc(method: string, params: unknown, notify = false): Promise<{ status: number; body: any; ms: number }> {
  const t = Date.now();
  const headers: Record<string, string> = {
    'content-type': 'application/json',
    accept: 'application/json, text/event-stream',
    authorization: `Bearer ${token}`,
  };
  if (session) headers['mcp-session-id'] = session;
  const msg: any = { jsonrpc: '2.0', method, params };
  if (!notify) msg.id = ++id;
  const r = await fetch(base, { method: 'POST', headers, body: JSON.stringify(msg) });
  const sid = r.headers.get('mcp-session-id');
  if (sid) session = sid;
  const text = await r.text();
  let body: any = null;
  if (text.trim().startsWith('{')) { try { body = JSON.parse(text); } catch { body = null; } }
  else {
    // SSE: take the last data: line that parses as a JSON-RPC response
    for (const line of text.split('\n')) {
      if (!line.startsWith('data:')) continue;
      try { const d = JSON.parse(line.slice(5)); if (d && (d.result || d.error)) body = d; } catch { /* skip */ }
    }
  }
  return { status: r.status, body, ms: Date.now() - t };
}
function rowsOf(body: any): number | null {
  const c = body?.result?.content;
  const txt = Array.isArray(c) && c[0]?.text ? c[0].text : '';
  try {
    const j = JSON.parse(txt);
    if (Array.isArray(j)) return j.length;
    if (j && Array.isArray(j.results)) return j.results.length;
  } catch { /* not json */ }
  return null;
}
const init = await rpc('initialize', { protocolVersion: '2025-03-26', capabilities: {}, clientInfo: { name: 't85-v3.1', version: '1' } });
console.log(JSON.stringify({ op: 'initialize', status: init.status, ok: !!init.body?.result, err: init.body?.error?.message?.slice(0, 120) ?? null, ms: init.ms }));
await rpc('notifications/initialized', {}, true);
for (let i = 0; i < n; i++) {
  const r = await rpc('tools/call', { name: 'search', arguments: { query, limit: 5 } });
  const isErr = r.body?.result?.isError ?? null;
  const errTxt = isErr ? String(r.body?.result?.content?.[0]?.text ?? '').slice(0, 160) : (r.body?.error?.message?.slice(0, 160) ?? null);
  console.log(JSON.stringify({ op: `search#${i + 1}`, status: r.status, rows: rowsOf(r.body), isError: isErr, err: errTxt, ms: r.ms }));
}
