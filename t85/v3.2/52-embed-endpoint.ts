// t85/v3.1/52-embed-endpoint.ts: a local OpenAI-compatible /v1/embeddings endpoint for the v3 rehearsal (bun).
//   MODE=mock   answers every request itself with deterministic unit vectors: ZERO metered calls. Lets v0.60's own
//               `gbrain embed --stale` run over the WHOLE green population and records, per request, exactly what it
//               would have sent to OpenAI: input count, chars, and cl100k_base tokens (the text-embedding-3 tokenizer,
//               counted with @dqbd/tiktoken from the app's own node_modules).
//   MODE=proxy  forwards each request to https://api.openai.com/v1 with the real key (OPENAI_KEY_FILE), and records the
//               same counts plus OpenAI's own usage.prompt_tokens and the x-ratelimit-* response headers. Used ONLY by
//               55-embed-sample-real.sh (<= 200 chunks). Every forwarded request is one metered call; they are counted.
//   MODE=relay  (no counting) forwards 127.0.0.1:$PORT to the proxy's unix socket $UPSTREAM_UNIX. The rehearsal postgres
//               runs with --network none and the app shares its network namespace, so the proxy (which needs the
//               internet) runs in its own container on a bridge network, listening on a unix socket in a shared dir,
//               and this relay is the app's OPENAI_BASE_URL inside the namespace.
//   DELAY_MS=N (mock) holds each answer N ms (provider latency), so the log's `inflight` shows the client's concurrency.
//   FAIL_AFTER=N (mock) answers 429 to every request after the Nth: the rate-limit/failure drill.
// Log: one JSON line per request to $LOG. Never logs input text. Listens on 127.0.0.1:$PORT, or on $LISTEN_UNIX.
import { get_encoding } from "/app/node_modules/@dqbd/tiktoken";
import { appendFileSync, readFileSync } from "fs";
import { createHash } from "crypto";

const MODE = process.env.MODE ?? "mock";
const PORT = Number(process.env.PORT ?? 8090);
const LOG = process.env.LOG ?? "/out/embed-requests.jsonl";
const FAIL_AFTER = Number(process.env.FAIL_AFTER ?? 0);
const DELAY_MS = Number(process.env.DELAY_MS ?? 0);   // mock: simulated provider latency per request
let inflight = 0;
const enc = get_encoding("cl100k_base");
let n = 0;
const key = MODE === "proxy" ? readFileSync(process.env.OPENAI_KEY_FILE!, "utf8").trim() : "";
const LISTEN_UNIX = process.env.LISTEN_UNIX;
const UPSTREAM_UNIX = process.env.UPSTREAM_UNIX;

function vec(text: string, dims: number): number[] {
  // deterministic pseudo-random unit vector seeded by the text hash (no meaning; exercises the write path only)
  let seed = createHash("md5").update(text).digest().readUInt32LE(0) || 1;
  const v = new Array(dims);
  let s = 0;
  for (let i = 0; i < dims; i++) { seed = (seed * 1103515245 + 12345) >>> 0; v[i] = (seed / 4294967296) - 0.5; s += v[i] * v[i]; }
  const k = 1 / Math.sqrt(s);
  for (let i = 0; i < dims; i++) v[i] = Math.round(v[i] * k * 1e6) / 1e6;
  return v;
}

Bun.serve({
  ...(LISTEN_UNIX ? { unix: LISTEN_UNIX } : { port: PORT, hostname: "127.0.0.1" }), idleTimeout: 255,
  async fetch(req) {
    const url = new URL(req.url);
    if (MODE === "relay") {
      const r = await fetch("http://proxy" + url.pathname, { method: req.method, unix: UPSTREAM_UNIX,
        headers: { "content-type": "application/json" }, body: await req.text() } as any);
      return new Response(await r.text(), { status: r.status, headers: { "content-type": "application/json" } });
    }
    if (!url.pathname.endsWith("/embeddings")) return new Response("not found", { status: 404 });
    const raw = await req.text();
    const body = JSON.parse(raw);
    const inputs: string[] = Array.isArray(body.input) ? body.input : [body.input];
    const seq = ++n;
    inflight++;
    try {
    // disallowed_special = []: count "<|endoftext|>"-style text as ordinary text. The default THROWS on it, which made the
    // first full run answer 500 for 8 pages (123 chunks) whose documents quote tokenizer special tokens.
    const toks = inputs.map(t => enc.encode(t, [], []).length);
    const rec: Record<string, unknown> = {
      seq, ts: new Date().toISOString(), mode: MODE, model: body.model, dims: body.dimensions ?? null,
      encoding_format: body.encoding_format ?? null, n: inputs.length,
      chars: inputs.reduce((a, t) => a + t.length, 0), tokens: toks.reduce((a, b) => a + b, 0),
      max_input_tokens: Math.max(...toks), body_bytes: raw.length, inflight,
    };
    if (MODE === "mock") {
      if (FAIL_AFTER && seq > FAIL_AFTER) {
        rec.status = 429; appendFileSync(LOG, JSON.stringify(rec) + "\n");
        return Response.json({ error: { message: "Rate limit reached (rehearsal mock, FAIL_AFTER)", type: "requests", code: "rate_limit_exceeded" } },
          { status: 429, headers: { "retry-after": "1" } });
      }
      if (DELAY_MS) await Bun.sleep(DELAY_MS);
      const dims = body.dimensions ?? 3072;
      rec.status = 200; appendFileSync(LOG, JSON.stringify(rec) + "\n");
      return Response.json({ object: "list", model: body.model,
        data: inputs.map((t, i) => ({ object: "embedding", index: i, embedding: vec(t, dims) })),
        usage: { prompt_tokens: rec.tokens, total_tokens: rec.tokens } });
    }
    // proxy: one real, metered call
    const t0 = Date.now();
    const up = await fetch("https://api.openai.com/v1/embeddings", { method: "POST",
      headers: { "content-type": "application/json", authorization: "Bear" + "er " + key }, body: raw });
    const text = await up.text();
    rec.status = up.status; rec.upstream_ms = Date.now() - t0; rec.metered_call = true;
    for (const h of ["x-ratelimit-limit-requests", "x-ratelimit-limit-tokens", "x-ratelimit-remaining-requests",
                     "x-ratelimit-remaining-tokens", "x-ratelimit-reset-requests", "x-ratelimit-reset-tokens", "openai-processing-ms"]) {
      rec[h] = up.headers.get(h);
    }
    try { const j = JSON.parse(text); rec.openai_prompt_tokens = j.usage?.prompt_tokens ?? null; rec.openai_model = j.model ?? null;
          rec.returned = Array.isArray(j.data) ? j.data.length : null; rec.returned_dims = j.data?.[0]?.embedding?.length ?? null;
          if (j.error) rec.error = String(j.error.message).slice(0, 200); } catch { rec.parse_error = true; }
    appendFileSync(LOG, JSON.stringify(rec) + "\n");
    return new Response(text, { status: up.status, headers: { "content-type": "application/json" } });
    } finally { inflight--; }
  },
});
console.log(`embed endpoint ${MODE} on ${LISTEN_UNIX ?? "127.0.0.1:" + PORT}, log ${LOG}`);
