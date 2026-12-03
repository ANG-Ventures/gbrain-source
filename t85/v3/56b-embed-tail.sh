#!/bin/bash
# t85/v3/56b-embed-tail.sh: the exact token count of the 8 pages (123 chunks) the FULL run's mock answered 500 (its
# tokenizer refused text that quotes "<|endoftext|>"; fixed in 52, and 58c showed OpenAI accepts such text: 200, 24
# tokens = tiktoken with special tokens as ordinary text). Rehearsal only: null those pages' vectors (run C embedded
# them), then the live command once more against the fixed mock; its log is exactly those chunks. Prints no slug.
. "$(dirname "$0")/lib.sh"
G=${1:-gbrain_v060}; L=$D/logs/embed
export AS=${AS:-gbrain_owner}; embed_home
# a failure line reads "<two words> <slug>: [embed(openai:...)] Internal Server Error": take the token before the colon
grep -v 'First error' "$L/run-FULL.err" | sed -nE 's/^.* ([^ ]+): \[embed\(openai:text-embedding-3-large\)\] Internal Server Error.*$/\1/p' | sort -u >"$D/sec/tail-slugs"
echo "tail_pages $(wc -l <"$D/sec/tail-slugs")"
qo "$G" -v slugs="$(paste -sd'|' "$D/sec/tail-slugs")" -f /dev/stdin <<<"update content_chunks c set embedding = null from pages p where p.id = c.page_id and p.slug = any(string_to_array(:'slugs', '|')) and c.embedding is not null" | sed 's/^/tail_nulled /'
app "$G" src/cli.ts embed --stale --dry-run --json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print("stale_tail_before", d.get("would_embed"))'
DK rm -f "$CARD-embed-ep" >/dev/null 2>&1 || true
DK run -d --name "$CARD-embed-ep" --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" -e MODE=mock -e PORT=8090 \
  -e LOG=/out/tail.jsonl -v "$APP":/app:ro -v "$D/v3":/v3:ro -v "$L":/out "$BUNIMG" bun /v3/52-embed-endpoint.ts >/dev/null; sleep 3
rc=0; XARGS="--init -e OPENAI_BASE_URL=http://127.0.0.1:8090/v1" app "$G" src/cli.ts embed --stale --max-usd 5 >"$L/run-tail.out" 2>"$L/run-tail.err" || rc=$?
echo "tail_run rc=$rc $(tail -1 "$L/run-tail.out" | cut -c1-120)"
DK rm -f "$CARD-embed-ep" >/dev/null; rm -f "$D/sec/tail-slugs"
python3 -c 'import json,sys; R=[json.loads(l) for l in open(sys.argv[1])]; print("tail_requests", len(R), "statuses", sorted({r["status"] for r in R}), "inputs", sum(r["n"] for r in R), "tokens", sum(r["tokens"] for r in R), "chars", sum(r["chars"] for r in R))' "$L/tail.jsonl"
app "$G" src/cli.ts embed --stale --dry-run --json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print("stale_after_tail", {k:d.get(k) for k in ("would_embed","would_restamp","failures")})'
