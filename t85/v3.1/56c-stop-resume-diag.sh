#!/bin/bash
# t85/v3/56c-stop-resume-diag.sh: re-drill of 56's run B (an operator stop after an earlier stop), with sampling, because
# run B sent its first 10 requests and then nothing for 88 s before the SIGTERM. Rehearsal only: null the vectors of
# NPAGES pages, run X (stopped after 20 s), then run Y sampled every 10 s (mock requests answered, client sessions by
# state/wait), stopped after 90 s, then run Z to completion. Prints no row text.
. "$(dirname "$0")/lib.sh"
G=${1:-gbrain_v060}; L=$D/logs/embed; NPAGES=${NPAGES:-300}
export AS=gbrain_owner; embed_home
EP=$CARD-embed-ep; RUN=$CARD-embed-run
mock() { DK rm -f "$EP" >/dev/null 2>&1 || true
  DK run -d --name "$EP" --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" -e MODE=mock -e PORT=8090 \
    -e "LOG=/out/$1.jsonl" -e DELAY_MS=1500 -v "$APP":/app:ro -v "$D/v3":/v3:ro -v "$L":/out "$BUNIMG" bun /v3/52-embed-endpoint.ts >/dev/null; sleep 3; }
start_run() { DK rm -f "$RUN" >/dev/null 2>&1 || true
  DK run -d --init --name "$RUN" --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" -e HOME=/tmp -e GBRAIN_HOME=/gh \
    -e "DATABASE_URL=postgresql://gbrain_owner@127.0.0.1:5432/$G?sslmode=disable" -e GBRAIN_TELEMETRY=off \
    -e OPENAI_BASE_URL=http://127.0.0.1:8090/v1 -v "$APP":/app:ro -v "$GH":/gh -w /app "$BUNIMG" \
    bun src/cli.ts embed --stale --max-usd 5 >/dev/null; }
stale() { app "$G" src/cli.ts embed --stale --dry-run --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("would_embed"))'; }
qo "$G" -c "with p as (select distinct page_id from content_chunks where embedding is not null order by page_id limit $NPAGES) update content_chunks c set embedding = null from p where c.page_id = p.page_id" | sed 's/^/nulled /'
echo "stale_before $(stale)"
mock diagX; start_run; sleep 20; DK stop -t 60 "$RUN" >/dev/null; echo "run_X stopped rc=$(DK inspect "$RUN" --format '{{.State.ExitCode}}') requests=$(wc -l <"$L/diagX.jsonl") stale=$(stale)"
mock diagY; start_run; T=$(date +%s)
for i in $(seq 9); do sleep 10
  echo "t+$(( $(date +%s) - T ))s answered=$(wc -l <"$L/diagY.jsonl") sessions=$(qo postgres -c "select string_agg(state||'/'||coalesce(wait_event,'-')||'x'||n, ' ') from (select state, wait_event, count(*) n from pg_stat_activity where datname='$G' and backend_type='client backend' and pid<>pg_backend_pid() group by 1,2) s")"
done
DK stop -t 60 "$RUN" >/dev/null; echo "run_Y stopped rc=$(DK inspect "$RUN" --format '{{.State.ExitCode}}') stale=$(stale)"
DK logs "$RUN" 2>&1 | grep -v -E '^\[embed.pages\]|^\s*$' | sed -E 's#^[^ ].*: \[#<page>: [#' | cut -c1-160 | sort | uniq -c | head -8
mock diagZ; start_run; DK wait "$RUN" | sed 's/^/run_Z rc=/'; echo "run_Z requests=$(wc -l <"$L/diagZ.jsonl") stale_after=$(stale)"
DK rm -f "$RUN" "$EP" >/dev/null
