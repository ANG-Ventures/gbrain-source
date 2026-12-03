#!/bin/bash
# t85/v3/55-embed-smoke.sh: smoke test of the embed plumbing on a throwaway database (2 synthetic pages): the mock
# endpoint answers, v0.60's `embed --stale --max-usd` runs non-interactively through OPENAI_BASE_URL, vectors land.
. "$(dirname "$0")/lib.sh"
db=t85_embedsmoke; L=$D/logs/embed; mkdir -p "$L"; chmod 777 "$L"
export AS=gbrain_owner
embed_home
qo postgres -c "drop database if exists $db" -c "create database $db template fresh" >/dev/null
for i in 1 2; do printf -- '---\ntitle: t85 smoke %s\n---\n\nSynthetic smoke page %s. %s\n' $i $i "$(printf 'word%s ' $(seq 1 400))" \
  | appi $db src/cli.ts put "t85-smoke/p$i" >/dev/null 2>&1 || echo "put rc=$?"; done
qo $db -c "select 'smoke_chunks', count(*), count(embedding) from content_chunks"
DK rm -f $CARD-smoke-ep >/dev/null 2>&1 || true
DK run -d --name $CARD-smoke-ep --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" -e MODE=mock -e PORT=8092 \
  -e LOG=/out/smoke.jsonl -v "$APP":/app:ro -v "$D/v3":/v3:ro -v "$L":/out "$BUNIMG" bun /v3/52-embed-endpoint.ts >/dev/null
sleep 3
rc=0; XARGS="-e OPENAI_BASE_URL=http://127.0.0.1:8092/v1" app $db src/cli.ts embed --stale --max-usd 1 >"$L/smoke.out" 2>"$L/smoke.err" || rc=$?
echo "smoke_embed rc=$rc"; tail -3 "$L/smoke.err" | cut -c1-200; tail -3 "$L/smoke.out" | cut -c1-200
qo $db -c "select 'smoke_after', count(*), count(embedding), count(*) filter (where model='openai:text-embedding-3-large'), count(embedding_input_hash) from content_chunks"
cat "$L/smoke.jsonl" 2>/dev/null | cut -c1-300
DK rm -f $CARD-smoke-ep >/dev/null; qo postgres -c "drop database $db" >/dev/null
