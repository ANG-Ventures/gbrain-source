#!/usr/bin/env bash
# t85/v3.2/embed-launch.sh: RUNBOOK v3.2 step 7, the full re-embed, as ONE launcher (card t_d6ce2b68, fix 1).
#
#   embed-launch.sh start    settle earlier runs, refuse unless the single authorization has >= $1 left, preflight
#                            (keyless), then start ONE detached run: embed --stale --catch-up --max-usd <what is left>
#   embed-launch.sh wait     follow the running container to its end, then settle it
#   embed-launch.sh settle   settle every finished run (idempotent): its spend goes into the ledger. meta.json is
#                            written BEFORE the container starts (id filled in after); a run dir with meta.json or
#                            an audit directory is charged; one with neither refuses `start` (never skipped)
#   embed-launch.sh status   the ledger: per run charged $, total, what is left of the authorization
#
# The authorization: CAP (default 100, the owner's single $100, Discord 1577959777290555423) across EVERY run and
# resume. Ledger = $W/embed/ledger.jsonl, one line per settled run. A run is charged
#     max( sum of its tracker's `record` actual_cost_usd  +  every reservation it opened and never settled
#          (an attempt in flight when it stopped: charged at its held ceiling, as gbrain itself charges it),
#          the run's own reported spent_usd (its --json result on a cost-cap stop) )
# read from the run's OWN budget audit (gbrain's BudgetTracker writes every reserve/record/release line to
# GBRAIN_AUDIT_DIR, which the launcher points at a per-run directory) - so a run killed by SIGTERM, OOM or a closed
# laptop is charged as fully as one that ended cleanly. Each new run gets --max-usd = CAP - ledger total, so all runs
# together stay under CAP (the v3.1 read: a plain rerun with the same cap spent 18% over). Under $1 left: refused.
#
# Before the key is read (inside the container, embed-preflight.ts): the database is gbrain_v060 by current_database()
# AND its OID (GREEN_OID in the receipt), schema 344, named ONLY by GBRAIN_DATABASE_URL (set explicitly here,
# DATABASE_URL unset), and the OpenAI endpoint gbrain resolves is https://api.openai.com/v1. A refused preflight
# starts nothing. The key is a read-only file mount, exported inside the container after the preflight.
# A previous container of the same name is removed before a relaunch; its log and audit stay in its run dir.
#
# Rehearsal (ace-media, MOCK ONLY): T85_REHEARSAL=1 with EMBED_MOCK_URL=<loopback mock>: the expected endpoint is the
# mock, no key file is mounted (a dummy key), image/network/db host come from EMBED_IMAGE/EMBED_NET/EMBED_DBHOST.
. "$(dirname "$0")/w-lib.sh"
V32=$(cd "$(dirname "$0")" && pwd)
: "${CAP:=100}"
MIN_LEFT=1                                   # under $1 left: refused (the rehearsal scales CAP and this together)
[ "${T85_REHEARSAL:-0}" = 1 ] && MIN_LEFT=${T85_MIN_LEFT:-1}
: "${NAME:=gbrain-t155-embed}"
E=$W/embed; mkdir -p "$E/runs"; LEDGER=$E/ledger.jsonl; touch "$LEDGER"
LIVE_ENDPOINT=https://api.openai.com/v1
if [ "${T85_REHEARSAL:-0}" = 1 ]; then
  : "${EMBED_MOCK_URL:?rehearsal needs EMBED_MOCK_URL}"; EXPECT_ENDPOINT=$EMBED_MOCK_URL
  # T85_EXPECT_LIVE=1 (rehearsal, preflight only): check the LIVE expectation (api.openai.com, no base URL override)
  if [ "${T85_EXPECT_LIVE:-0}" = 1 ]; then EXPECT_ENDPOINT=$LIVE_ENDPOINT; EMBED_MOCK_URL=; fi
else
  [ -z "${EMBED_MOCK_URL:-}" ] || die "EMBED_MOCK_URL is set outside a rehearsal"
  EXPECT_ENDPOINT=$LIVE_ENDPOINT
  : "${EMBED_IMAGE:=gbrain-server:$(need M | cut -c1-12)-arm64}"
  : "${EMBED_NET:=gbrain_default}"
  : "${EMBED_DBHOST:=postgres}"
  : "${PW_FILE:=$STACK/secrets/pg-password}"
  : "${CFG_FILE:=$STACK/secrets/config.json}"
  : "${KEY_FILE:=$STACK/secrets/openai-key}"
fi
: "${EMBED_DB:=gbrain_v060}"
# the OpenAI base URL the container gets: empty on live (gbrain then resolves the recipe default, api.openai.com),
# the mock in a rehearsal; T85_TEST_BASE_URL (rehearsal only) plants a wrong one for the refusal test
BASEURL=${EMBED_MOCK_URL:-}
[ "${T85_REHEARSAL:-0}" = 1 ] && [ -n "${T85_TEST_BASE_URL+x}" ] && BASEURL=$T85_TEST_BASE_URL
: "${EMBED_XARGS:=}"

ledger_total() { python3 - "$LEDGER" <<'PY'
import json,sys
t=0.0
for l in open(sys.argv[1]):
    l=l.strip()
    if l: t+=float(json.loads(l)["charged_usd"])
print(f"{t:.6f}")
PY
}

settle_one() {  # settle_one <run dir>: 0 settled, 2 still running, 4 cannot be accounted for
  local rd=$1 cid rc
  [ -e "$rd/settled.json" ] && return 0
  # meta.json is written BEFORE the container starts; its id is filled in after. A run dir with an audit directory is
  # a run that may have spent: charged from its audit, with or without meta.json or a container id. Neither: refuse.
  if [ -e "$rd/meta.json" ]; then
    cid=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("container_id") or "")' "$rd/meta.json") \
      || { say "settle: $(basename "$rd") has an unreadable meta.json"; return 4; }
  elif [ -d "$rd/audit" ]; then cid=""
  else say "settle: cannot account for run dir $(basename "$rd") (no meta.json, no audit directory)"; return 4; fi
  # no id recorded (the launcher died between the start and the id write): find the container by its run label
  [ -n "$cid" ] || cid=$(docker ps -aq --no-trunc --filter "label=t85.embed.run=$(basename "$rd")" | head -1)
  if [ -n "$cid" ] && docker inspect "$cid" >/dev/null 2>&1; then
    [ "$(docker inspect "$cid" --format '{{.State.Running}}')" = true ] && { say "settle: $(basename "$rd") still running"; return 2; }
    rc=$(docker inspect "$cid" --format '{{.State.ExitCode}}')
    docker logs "$cid" >"$rd/container.log" 2>&1 || true
  else
    rc=gone   # the container was removed by hand: its audit dir is still the record of what it spent
  fi
  python3 - "$rd" "$rc" "$LEDGER" "$cid" <<'PY'
import json, os, sys, glob, time
rd, rc, ledger, cid = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
mp = os.path.join(rd, "meta.json")
meta = json.load(open(mp)) if os.path.exists(mp) else {}
held, rec_usd, rec_n, rel_n, tokens = {}, 0.0, 0, 0, 0
for f in sorted(glob.glob(os.path.join(rd, "audit", "*.jsonl"))):
    for line in open(f):
        try: e = json.loads(line)
        except ValueError: continue
        ev, r = e.get("event"), e.get("reservation")
        if ev == "reserve" and r: held[r] = float(e.get("projected_cost_usd") or 0)
        elif ev == "record":
            rec_usd += float(e.get("actual_cost_usd") or 0); rec_n += 1; tokens += int(e.get("input_tokens") or 0)
            if r: held.pop(r, None)
        elif ev == "release" and r: held.pop(r, None); rel_n += 1
reported = None
p = os.path.join(rd, "out", "result.json")
if os.path.exists(p):
    try:
        txt = open(p).read(); i = txt.find("{")
        res = json.loads(txt[i:]) if i >= 0 else {}
        res = res.get("data", res) if isinstance(res, dict) else {}
        if isinstance(res, dict) and res.get("spent_usd") is not None: reported = float(res["spent_usd"])
    except ValueError: pass
outstanding = sum(held.values())
charged = max(rec_usd + outstanding, reported or 0.0)
s = {"run_id": meta.get("run_id") or os.path.basename(rd.rstrip("/")), "container_id": (meta.get("container_id") or cid)[:12],
     "exit": rc, "max_usd_given": meta.get("max_usd"), "meta": "present" if meta else "absent",
     "records": rec_n, "releases": rel_n, "input_tokens": tokens, "record_usd": round(rec_usd, 8),
     "outstanding_reservations": len(held), "outstanding_usd": round(outstanding, 8),
     "reported_spent_usd": reported, "charged_usd": round(charged, 8), "settled_at": time.strftime("%Y-%m-%dT%H:%M:%S%z")}
json.dump(s, open(os.path.join(rd, "settled.json"), "w"), indent=1)
open(ledger, "a").write(json.dumps(s, sort_keys=True) + "\n")
print("SETTLED " + json.dumps(s, sort_keys=True))
PY
}

settle_all() {
  local rd r=0
  for rd in "$E"/runs/*/; do [ -d "$rd" ] || continue; settle_one "${rd%/}" || r=$?; done   # no run dir is skipped
  return $r
}

status() {
  local t; t=$(ledger_total)
  echo "LEDGER file=$LEDGER runs=$(grep -c . "$LEDGER" || true) charged_usd=$t cap_usd=$CAP left_usd=$(python3 -c "print(f'{$CAP-$t:.6f}')")"
}

preflight() {  # keyless one-off container: the same checks the run repeats before it reads the key
  # shellcheck disable=SC2086
  docker run --rm --network "$EMBED_NET" --entrypoint sh $EMBED_XARGS -e GBRAIN_HOME=/tmp/gh -e GBRAIN_TELEMETRY=off -e OPENAI_BASE_URL="$BASEURL" \
    -e EXPECT_DB="$EMBED_DB" -e EXPECT_OID="$GREEN" -e EXPECT_VERSION=344 -e EXPECT_ENDPOINT="$EXPECT_ENDPOINT" \
    -v "$PW_FILE:/run/secrets/pg-password:ro" -v "$CFG_FILE:/run/secrets/config.json:ro" -v "$V32:/v32:ro" \
    "$EMBED_IMAGE" -c "$INNER_PRE"' && echo PREFLIGHT_DONE'
}

# the container's shell: db URL from the password file, config into GBRAIN_HOME, preflight, THEN the key, then embed
INNER_PRE='set -e; unset DATABASE_URL OPENAI_API_KEY; mkdir -p /tmp/gh/.gbrain; cp /run/secrets/config.json /tmp/gh/.gbrain/config.json
P=$(bun -e "process.stdout.write(encodeURIComponent(require(\"fs\").readFileSync(\"/run/secrets/pg-password\",\"utf8\").trim()))")
export GBRAIN_DATABASE_URL="postgresql://gbrain:$P@${DBHOST}:5432/${EXPECT_DB}?sslmode=disable"
cd /app; bun /v32/embed-preflight.ts'

case ${1:-} in
preflight)
  GREEN=$(need GREEN_OID); INNER_PRE=${INNER_PRE//\$\{DBHOST\}/$EMBED_DBHOST}
  out=$(preflight 2>&1) || true; printf '%s\n' "$out"
  printf '%s\n' "$out" | grep -qx PREFLIGHT_DONE || die "embed preflight refused"
  ;;
start)
  if [ "${T85_EXPECT_LIVE:-0}" = 1 ]; then die "T85_EXPECT_LIVE is for the preflight only (a rehearsal never calls the provider)"; fi
  GREEN=$(need GREEN_OID)
  r=0; settle_all || r=$?
  [ "$r" = 0 ] || { [ "$r" = 2 ] && die "a run is still in progress (embed-launch.sh wait)"; die "settle could not account for every run dir (see above): nothing started"; }
  docker inspect "$NAME" >/dev/null 2>&1 && [ "$(docker inspect "$NAME" --format '{{.State.Running}}')" = true ] && die "$NAME is running"
  T=$(ledger_total); LEFT=$(python3 -c "print(f'{$CAP-$T:.6f}')")
  python3 -c "import sys; sys.exit(0 if $LEFT >= $MIN_LEFT else 1)" || die "authorization exhausted: charged \$$T of \$$CAP, \$$LEFT left (< \$$MIN_LEFT): ask the owner"
  [ "${T85_REHEARSAL:-0}" = 1 ] || [ -r "$KEY_FILE" ] || die "no key file $KEY_FILE"
  INNER_PRE=${INNER_PRE//\$\{DBHOST\}/$EMBED_DBHOST}
  say "embed: preflight (keyless) db=$EMBED_DB oid=$GREEN endpoint=$EXPECT_ENDPOINT"
  out=$(preflight 2>&1) || true
  printf '%s\n' "$out" | tee -a "$W/window.log"
  printf '%s\n' "$out" | grep -qx PREFLIGHT_DONE || die "embed preflight refused (nothing started)"
  RUN=$(date -u +%Y%m%dT%H%M%SZ); RD=$E/runs/$RUN; mkdir -p "$RD/audit" "$RD/out"; chmod 0777 "$RD/audit" "$RD/out"
  if docker inspect "$NAME" >/dev/null 2>&1; then   # the previous (stopped) run's container: its log is in its run dir
    docker rm "$NAME" >/dev/null; say "embed: removed the previous stopped $NAME"
  fi
  KEYARGS=""; KEYSH="export OPENAI_API_KEY=sk-rehearsal-mock-no-key"
  if [ "${T85_REHEARSAL:-0}" != 1 ]; then KEYARGS="-v $KEY_FILE:/run/secrets/openai-key:ro"; KEYSH='export OPENAI_API_KEY="$(cat /run/secrets/openai-key)"'; fi
  say "embed: start run $RUN with --max-usd $LEFT (cap $CAP, charged so far $T)"
  # meta.json BEFORE the container starts (container named by NAME and labelled with the run): a launcher that dies
  # after `docker run` leaves a run dir that settle can still charge. The container id is filled in after.
  meta() {  # meta <container id or "">
    python3 -c 'import json,os,sys; p=sys.argv[11]; json.dump({"run_id":sys.argv[1],"container_name":sys.argv[2],"container_id":sys.argv[3],"max_usd":float(sys.argv[4]),"cap_usd":float(sys.argv[5]),"charged_before":float(sys.argv[6]),"db":sys.argv[7],"oid":sys.argv[8],"endpoint":sys.argv[9],"image":sys.argv[10]}, open(p+".tmp","w"), indent=1); os.replace(p+".tmp",p)' \
      "$RUN" "$NAME" "$1" "$LEFT" "$CAP" "$T" "$EMBED_DB" "$GREEN" "$EXPECT_ENDPOINT" "$EMBED_IMAGE" "$RD/meta.json"
  }
  meta ""
  # shellcheck disable=SC2086
  CID=$(docker run -d --init --name "$NAME" --label "t85.embed.run=$RUN" --network "$EMBED_NET" --entrypoint sh $EMBED_XARGS $KEYARGS \
    -e GBRAIN_HOME=/tmp/gh -e GBRAIN_TELEMETRY=off -e GBRAIN_AUDIT_DIR=/audit -e OPENAI_BASE_URL="$BASEURL" \
    -e EXPECT_DB="$EMBED_DB" -e EXPECT_OID="$GREEN" -e EXPECT_VERSION=344 -e EXPECT_ENDPOINT="$EXPECT_ENDPOINT" \
    -v "$PW_FILE:/run/secrets/pg-password:ro" -v "$CFG_FILE:/run/secrets/config.json:ro" -v "$V32:/v32:ro" \
    -v "$RD/audit:/audit" -v "$RD/out:/out" "$EMBED_IMAGE" \
    -c "$INNER_PRE >/out/preflight.out; $KEYSH; exec bun /app/src/cli.ts embed --stale --catch-up --max-usd $LEFT --json >/out/result.json")
  # rehearsal only: the launcher dies right after the container started, before the id write (r-embed-ledger-hole.sh)
  if [ "${T85_REHEARSAL:-0}" = 1 ] && [ "${T85_DIE_AFTER_RUN:-0}" = 1 ]; then kill -KILL $$; fi
  meta "$CID"
  echo "EMBED=started run=$RUN container=${CID:0:12} max_usd=$LEFT  (watch: docker logs -f $NAME; stop: docker stop $NAME; then: $0 wait)"
  ;;
wait)
  docker inspect "$NAME" >/dev/null 2>&1 || die "no $NAME container"
  docker wait "$NAME" >/dev/null || true
  settle_all; status ;;
settle) settle_all; status ;;
status) status ;;
*) sed -n '2,10p' "$0"; exit 64 ;;
esac
