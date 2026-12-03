#!/bin/bash
# t85/v3/58-embed-sample-real.sh: ruling 1's proof of the embed path with REAL metered calls, bounded to <= 200 chunks.
# v0.60's own `gbrain embed --slugs <pages> --max-usd 0.05` on green (after the rebuild, before the full mock run), with
# OPENAI_BASE_URL pointing at a relay in the rehearsal namespace -> unix socket -> the counting proxy (52, MODE=proxy) on
# a bridge network -> api.openai.com with the live embedding key (1Password ref of deploy/stack/env.schema.toml
# "openai-key"; never printed, file 0600 under $D/sec, shredded at the end). The app container never holds the key.
# Every proxied request is ONE metered call and is counted. Prints aggregates only (no slug, no text).
# Needs: $D/sec/openai-key (written by the operator of this rehearsal; see RESULT.md), green after 30-green.sh.
. "$(dirname "$0")/lib.sh"
G=${1:-gbrain_v060}; MAXCH=${MAXCH:-200}
L=$D/logs/embed; mkdir -p "$L" "$D/sock"; chmod 777 "$L" "$D/sock"
export AS=${AS:-gbrain_owner}
embed_home
[ -s "$D/sec/openai-key" ] || { echo "no key file"; exit 1; }
PX=$CARD-sample-proxy; RL=$CARD-sample-relay
cleanup() { DK rm -f "$PX" "$RL" >/dev/null 2>&1 || true; shred -u "$D/sec/openai-key" 2>/dev/null || rm -f "$D/sec/openai-key"; rm -f "$D/sock/p.sock" "$D/sec/sample-slugs"; }
trap cleanup EXIT
# the sample: whole pages of source default, no embed_skip, 3..40 vectorless text chunks each, until <= MAXCH chunks
qo "$G" -At -c "
  with c as (select p.id, p.slug, count(*) n from pages p join content_chunks c on c.page_id = p.id
              where p.deleted_at is null and p.source_id = 'default' and not (coalesce(p.frontmatter,'{}'::jsonb) ? 'embed_skip')
                and c.embedding is null and c.modality = 'text' group by 1,2 having count(*) between 3 and 40),
       r as (select *, sum(n) over (order by md5(slug)) cum from c)
  select slug from r where cum <= $MAXCH order by md5(slug)" >"$D/sec/sample-slugs"
NS=$(wc -l <"$D/sec/sample-slugs")
# psql substitutes :'slugs' only in scripts, not in -c: feed the SQL on stdin
SAMPLE_CHUNKS=$(qo "$G" -At -v slugs="$(paste -sd, "$D/sec/sample-slugs")" -f /dev/stdin <<<"select count(*) from content_chunks c join pages p on p.id=c.page_id where p.source_id='default' and p.slug = any(string_to_array(:'slugs', ',')) and c.embedding is null and c.modality='text'")
echo "sample_pages $NS sample_chunks $SAMPLE_CHUNKS (limit $MAXCH)"
[ "$SAMPLE_CHUNKS" -le "$MAXCH" ] || { echo "sample too big"; exit 1; }
DK run -d --name "$PX" --pull=never -u "$(id -u):$(id -g)" -e MODE=proxy -e LISTEN_UNIX=/sock/p.sock \
  -e OPENAI_KEY_FILE=/sec/openai-key -e LOG=/out/sample-real.jsonl -v "$APP":/app:ro -v "$D/v3":/v3:ro -v "$L":/out \
  -v "$D/sock":/sock -v "$D/sec":/sec:ro "$BUNIMG" bun /v3/52-embed-endpoint.ts >/dev/null
DK run -d --name "$RL" --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" -e MODE=relay -e PORT=8091 \
  -e UPSTREAM_UNIX=/sock/p.sock -v "$APP":/app:ro -v "$D/v3":/v3:ro -v "$D/sock":/sock "$BUNIMG" bun /v3/52-embed-endpoint.ts >/dev/null
sleep 3
mapfile -t S <"$D/sec/sample-slugs"
t0; rc=0
XARGS="--init -e OPENAI_BASE_URL=http://127.0.0.1:8091/v1" app "$G" src/cli.ts embed --slugs "${S[@]}" --source default --max-usd 0.05 \
  >"$L/sample-real.out" 2>"$L/sample-real.err" || rc=$?
t1 sample_real
echo "sample_embed rc=$rc"; tail -2 "$L/sample-real.err" | sed -E 's/[[:cntrl:]]\[[0-9;]*m//g' | cut -c1-300
qo "$G" -At -v slugs="$(paste -sd, "$D/sec/sample-slugs")" -f /dev/stdin <<<"select 'sample_after', count(*) chunks, count(c.embedding) with_vector, count(*) filter (where vector_dims(c.embedding)=1536) dims_1536, count(*) filter (where c.model='openai:text-embedding-3-large') label_ok, count(c.embedding_input_hash) input_recorded, round(avg(sqrt(-(c.embedding <#> c.embedding)))::numeric, 4) mean_norm from content_chunks c join pages p on p.id=c.page_id where p.source_id='default' and p.slug = any(string_to_array(:'slugs', ',')) and c.modality='text'"
python3 - "$L/sample-real.jsonl" <<'PY'
import json,sys
R=[json.loads(l) for l in open(sys.argv[1])]
print("metered_calls", len(R), "statuses", sorted({r['status'] for r in R}), "inputs", sum(r['n'] for r in R),
      "tokens_tiktoken", sum(r['tokens'] for r in R), "tokens_openai", sum((r.get('openai_prompt_tokens') or 0) for r in R),
      "model_sent", sorted({r['model'] for r in R}), "dims_sent", sorted({str(r['dims']) for r in R}),
      "returned_dims", sorted({str(r.get('returned_dims')) for r in R}), "upstream_ms", [r.get('upstream_ms') for r in R])
for k in ("x-ratelimit-limit-requests","x-ratelimit-limit-tokens","x-ratelimit-remaining-requests","x-ratelimit-remaining-tokens",
          "x-ratelimit-reset-requests","x-ratelimit-reset-tokens","openai-processing-ms"):
    print(k, [r.get(k) for r in R])
PY
