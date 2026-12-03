#!/bin/bash
# t85/v3.1/58b-sample-readback.sh: the readbacks of 58-embed-sample-real.sh, run on their own (the first run's readback query
# had an operator-precedence error after the embed had succeeded; its exit trap had already removed the slug list).
# Right after 58 and before the full run, the sample is exactly the set of chunks on green that hold a vector.
. "$(dirname "$0")/lib.sh"
G=${1:-gbrain_v060}; L=$D/logs/embed
qo "$G" -c "select 'sample_after', count(distinct c.page_id) pages, count(*) chunks_with_vector, count(*) filter (where vector_dims(c.embedding)=1536) dims_1536, count(*) filter (where c.model='openai:text-embedding-3-large') label_ok, count(c.embedding_input_hash) input_recorded, count(*) filter (where c.embedded_text_hash = md5(c.chunk_text)) text_hash_ok, round(avg(sqrt(-(c.embedding <#> c.embedding)))::numeric, 4) mean_norm from content_chunks c where c.embedding is not null"
qo "$G" -c "select 'sample_pages_fully_embedded', count(*) from (select page_id from content_chunks where modality='text' group by 1 having count(embedding) > 0 and count(embedding) = count(*)) x"
python3 - "$L/sample-real.jsonl" <<'PY'
import json,sys
R=[json.loads(l) for l in open(sys.argv[1])]
print("metered_calls", len(R), "statuses", sorted({r['status'] for r in R}), "inputs", sum(r['n'] for r in R),
      "tokens_tiktoken", sum(r['tokens'] for r in R), "tokens_openai", sum((r.get('openai_prompt_tokens') or 0) for r in R),
      "model_sent", sorted({r['model'] for r in R}), "dims_sent", sorted({str(r['dims']) for r in R}),
      "returned_dims", sorted({str(r.get('returned_dims')) for r in R}), "openai_model", sorted({str(r.get('openai_model')) for r in R}))
print("per_call inputs", [r['n'] for r in R]); print("per_call tokens tiktoken/openai", [(r['tokens'], r.get('openai_prompt_tokens')) for r in R])
print("upstream_ms", [r.get('upstream_ms') for r in R]); print("max_inflight", max(r.get('inflight',0) for r in R))
for k in ("x-ratelimit-limit-requests","x-ratelimit-limit-tokens","x-ratelimit-remaining-requests","x-ratelimit-remaining-tokens",
          "x-ratelimit-reset-requests","x-ratelimit-reset-tokens","openai-processing-ms"):
    print(k, sorted({str(r.get(k)) for r in R})[:6])
PY
