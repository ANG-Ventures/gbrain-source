#!/bin/bash
# t85/v3/56d-resume-after-stall.sh: finish 56c (its run Z never started: the script stopped on a grep with no match after
# run Y). Rehearsal-only deviation, logged: green is fenced (W11) when this runs, so the fence is lifted for the run and
# put back after. Run Z = the live command against the mock (1.5 s answers), sampled every 10 s: mock requests answered,
# the run container's CPU, the DB sessions; to completion; then stale must be 0.
. "$(dirname "$0")/lib.sh"
G=${1:-gbrain_v060}; L=$D/logs/embed
export AS=gbrain_owner; embed_home
EP=$CARD-embed-ep; RUN=$CARD-embed-run
stale() { app "$G" src/cli.ts embed --stale --dry-run --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("would_embed"))'; }
echo "fence_off_for_run $(qo "$G" -c "select t85_fence_off()")"
echo "stale_before $(stale)"
DK rm -f "$EP" "$RUN" >/dev/null 2>&1 || true
DK run -d --name "$EP" --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" -e MODE=mock -e PORT=8090 \
  -e LOG=/out/diagZ.jsonl -e DELAY_MS=1500 -v "$APP":/app:ro -v "$D/v3":/v3:ro -v "$L":/out "$BUNIMG" bun /v3/52-embed-endpoint.ts >/dev/null; sleep 3
DK run -d --init --name "$RUN" --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" -e HOME=/tmp -e GBRAIN_HOME=/gh \
  -e "DATABASE_URL=postgresql://gbrain_owner@127.0.0.1:5432/$G?sslmode=disable" -e GBRAIN_TELEMETRY=off \
  -e OPENAI_BASE_URL=http://127.0.0.1:8090/v1 -v "$APP":/app:ro -v "$GH":/gh -w /app "$BUNIMG" bun src/cli.ts embed --stale --max-usd 5 >/dev/null
T=$(date +%s)
while [ "$(DK inspect "$RUN" --format '{{.State.Running}}')" = true ]; do
  sleep 10
  a=0; [ -f "$L/diagZ.jsonl" ] && a=$(wc -l <"$L/diagZ.jsonl")
  echo "t+$(( $(date +%s) - T ))s answered=$a run_cpu=$(DK stats --no-stream --format '{{.CPUPerc}}' "$RUN" 2>/dev/null) sessions=$(qo postgres -c "select string_agg(state||'/'||coalesce(wait_event,'-')||'x'||n, ' ') from (select state, wait_event, count(*) n from pg_stat_activity where datname='$G' and backend_type='client backend' and pid<>pg_backend_pid() group by 1,2) s")"
  [ $(( $(date +%s) - T )) -gt 900 ] && { echo "giving up after 900 s"; break; }
done
echo "run_Z rc=$(DK inspect "$RUN" --format '{{.State.ExitCode}}') secs=$(( $(date +%s) - T ))"
DK logs "$RUN" 2>&1 | { grep -E 'content-drift|Embedded|aborted|skipping|failed' || true; } | sed -E 's#(First error: )[^:]+: #\1<slug>: #' | cut -c1-200
DK rm -f "$RUN" "$EP" >/dev/null
echo "stale_after $(stale)"
echo "fence_on_again $(qo "$G" -c "select t85_fence_on('$CARD')")"; echo "fence_status $(qo "$G" -c "select * from t85_fence_status()")"
