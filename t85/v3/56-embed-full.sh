#!/bin/bash
# t85/v3/56-embed-full.sh: RUNBOOK v3 step 7 rehearsed with ZERO metered calls. v0.60's own embed path
# (`gbrain embed --stale --max-usd <cap>`, the exact live command) runs over the WHOLE green population against the
# local mock endpoint (52-embed-endpoint.ts, MODE=mock, OPENAI_BASE_URL), which records per request exactly what would
# have been sent to OpenAI: inputs, chars, cl100k_base tokens.
#   FULL   one clean, uninterrupted run over the whole population: the EXACT count of what the live run sends
#          (every stale chunk once), its local wall time (the floor under the rate-limited live time), stale -> 0.
#   drill  (rehearsal only) the vectors of DRILL_PAGES pages are nulled again so there is work left, then:
#          run A  the mock answers 429 after FAIL_AFTER requests (a rate-limit wall): what the run does, what it banks
#          (runs B and C answer after DRILL_DELAY_MS, a provider-latency stand-in, so the log's `inflight` shows how
#           many requests v0.60 keeps open at once: the concurrency the live wall-time estimate needs)
#          run B  a clean mock, stopped with SIGTERM (docker stop) after STOP_AFTER_S seconds: the operator's stop
#          run C  a clean mock, to completion: resume picks up exactly the rest; stale -> 0 again
# Usage: 56-embed-full.sh [green=gbrain_v060]
. "$(dirname "$0")/lib.sh"
G=${1:-gbrain_v060}
L=$D/logs/embed; mkdir -p "$L"; chmod 777 "$L"
export AS=${AS:-gbrain_owner}
embed_home
: "${CAP_USD:=150}" "${FAIL_AFTER:=40}" "${STOP_AFTER_S:=90}" "${DRILL_DELAY_MS:=1500}" "${DRILL_PAGES:=1000}"
EP=$CARD-embed-ep; RUN=$CARD-embed-run
mock_up() {  # $1 log name, $2 FAIL_AFTER, $3 DELAY_MS (provider latency stand-in)
  DK rm -f "$EP" >/dev/null 2>&1 || true
  DK run -d --name "$EP" --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" -e MODE=mock -e PORT=8090 \
    -e "LOG=/out/$1.jsonl" -e "FAIL_AFTER=$2" -e "DELAY_MS=${3:-0}" -v "$APP":/app:ro -v "$D/v3":/v3:ro -v "$L":/out \
    "$BUNIMG" bun /v3/52-embed-endpoint.ts >/dev/null
  for _ in $(seq 30); do DK logs "$EP" 2>&1 | grep -q 'embed endpoint' && break; sleep 1; done
}
vectors() { qo "$G" -c "select count(embedding) from content_chunks"; }
summ() {  # $1 log name
  python3 - "$L/$1.jsonl" <<'PY'
import json,sys
R=[json.loads(l) for l in open(sys.argv[1])] if __import__('os').path.exists(sys.argv[1]) else []
ok=[r for r in R if r.get('status')==200]; bad=[r for r in R if r.get('status')!=200]
print("requests", len(R), "ok", len(ok), "429", len(bad), "inputs_ok", sum(r['n'] for r in ok),
      "tokens_ok", sum(r['tokens'] for r in ok), "chars_ok", sum(r['chars'] for r in ok),
      "max_inputs_per_req", max([r['n'] for r in R] or [0]), "max_tokens_per_req", max([r['tokens'] for r in R] or [0]),
      "max_tokens_per_input", max([r['max_input_tokens'] for r in R] or [0]), "max_inflight", max([r.get('inflight',0) for r in R] or [0]),
      "models", sorted({r['model'] for r in R}), "dims", sorted({str(r['dims']) for r in R}))
PY
}
run_embed() {  # $1 label; runs the live command; prints rc + elapsed
  local t=$(date +%s) rc=0
  XARGS="--init --name $RUN -e OPENAI_BASE_URL=http://127.0.0.1:8090/v1" app "$G" src/cli.ts embed --stale --max-usd "$CAP_USD" \
    >"$L/run-$1.out" 2>"$L/run-$1.err" || rc=$?
  echo "run_$1 rc=$rc secs=$(( $(date +%s) - t )) vectors_now=$(vectors)"
  tail -3 "$L/run-$1.err" | sed -E 's/[[:cntrl:]]\[[0-9;]*m//g' | cut -c1-300
  tail -2 "$L/run-$1.out" | cut -c1-300
}
stale() {  # $1 label
  app "$G" src/cli.ts embed --stale --dry-run --json >"$L/stale-$1.json" 2>"$L/stale-$1.err" || echo "dry-run rc=$?"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("stale_"+sys.argv[2], {k:d.get(k) for k in ("would_embed","would_restamp","failures")})' "$L/stale-$1.json" "$1"
}
phase "embed: before"; echo "vectors_before $(vectors)"; stale before
phase "embed FULL: the live command, uninterrupted, whole population"; t0
mock_up full 0; run_embed FULL; summ full; t1 embed_full
qo "$G" -c "select 'after_full', count(*) filter (where modality='text') text_chunks, count(embedding) with_vector, count(*) filter (where embedding is not null and model='openai:text-embedding-3-large') labelled_target, count(embedding_input_hash) input_recorded, count(*) filter (where embedding is not null and embedded_text_hash is distinct from md5(chunk_text)) text_hash_off from content_chunks"
stale after_full
phase "drill: null the vectors of $DRILL_PAGES pages again (rehearsal only), so the stop/resume runs have work"
qo "$G" -c "with p as (select distinct page_id from content_chunks where embedding is not null order by page_id limit $DRILL_PAGES) update content_chunks c set embedding = null from p where c.page_id = p.page_id and c.embedding is not null returning 1" | wc -l | sed 's/^/drill_nulled_chunks /'
stale drill_before
phase "drill run A: rate-limit wall (mock 429 after $FAIL_AFTER requests)"
mock_up runA "$FAIL_AFTER"; run_embed A; summ runA; stale after_A
phase "drill run B: operator stop (SIGTERM after ${STOP_AFTER_S}s)"
mock_up runB 0 "$DRILL_DELAY_MS"
( sleep "$STOP_AFTER_S"; DK stop -t 60 "$RUN" >/dev/null 2>&1 ) &
run_embed B; wait; summ runB; stale after_B
phase "drill run C: resume to completion"
mock_up runC 0 "$DRILL_DELAY_MS"; run_embed C; summ runC
DK rm -f "$EP" >/dev/null
stale after_C
qo "$G" -c "select 'after_drill', count(*) filter (where modality='text') text_chunks, count(embedding) with_vector from content_chunks"
