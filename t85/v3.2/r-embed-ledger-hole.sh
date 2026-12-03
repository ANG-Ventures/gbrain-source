#!/bin/bash
# t85/v3.2/r-embed-ledger-hole.sh (rehearsal, ace-media, MOCK ONLY: 0 metered calls; card t_c36de475 item 1).
# The spend-ledger hole: the launcher dies after `docker run -d` and before it records the run. The run still spends.
# The next `start` must charge that spend and pass --max-usd = CAP - charged, never the full CAP again.
#   L1  launcher killed after the container start (T85_DIE_AFTER_RUN=1); the run finishes and bills the mock; then
#       `start`: PASS when the killed run is in the ledger at >= what the mock billed and the new --max-usd = CAP - that
#   L2  a run dir with an audit directory and no meta.json (killed before the meta write): charged from its audit
#   L3  a run dir the launcher cannot account for (no meta.json, no audit directory): `start` REFUSES
# Needs: the rehearsal postgres ($PG) with the fixture green (r-green-fixture.sh), $APP with deps.
. "$(dirname "$0")/lib.sh"
set +e +o pipefail
V=$(cd "$(dirname "$0")" && pwd)
L=$D/logs/hole; mkdir -p "$L" "$D/sec"; chmod 777 "$L"
PRICE=0.00000013
export T85_REHEARSAL=1 T85_DOCKER_SUDO=1 PGC=$PG EMBED_IMAGE=$BUNIMG EMBED_NET="container:$PG" EMBED_DBHOST=127.0.0.1
export EMBED_MOCK_URL=http://127.0.0.1:8090/v1 PW_FILE=$D/sec/pw CFG_FILE=$D/sec/config.json
export EMBED_XARGS="-u $(id -u):$(id -g) -v $APP:/app:ro" CAP=0.06 T85_MIN_LEFT=0.0003
echo dummy-trust-auth >"$PW_FILE"; chmod 644 "$PW_FILE"
printf '%s\n' '{"engine":"postgres","embedding_model":"openai:text-embedding-3-large","embedding_dimensions":1536,"schema_pack":"gbrain-base-v2","mcp":{"publish_skills":true},"self_upgrade":{"mode":"off","mode_prompted":true},"link_resolution":{"global_basename":true},"provider_base_urls":{"llama-server-reranker":"http://rerank-proxy:18085/v1"}}' >"$CFG_FILE"; chmod 644 "$CFG_FILE"
GREEN=$(q postgres -c "select oid from pg_database where datname='gbrain_v060'")
EP=$CARD-embed-ep; N=gbrain-t155-embed; EL="bash $V/embed-launch.sh"
FAIL=0; ok() { echo "PASS $*"; }; bad() { echo "FAIL $*"; FAIL=1; }
step() { printf '\n%s ===== %s\n' "$(date -Is)" "$*"; }
mock_up() {
  DK rm -f "$EP" >/dev/null 2>&1 || true; rm -f "$L/$1.jsonl"
  DK run -d --name "$EP" --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" -e MODE=mock -e PORT=8090 \
    -e "LOG=/out/$1.jsonl" -e DELAY_MS=0 -v "$APP":/app:ro -v "$V":/v3:ro -v "$L":/out "$BUNIMG" bun /v3/52-embed-endpoint.ts >/dev/null
  for _ in $(seq 30); do DK logs "$EP" 2>&1 | grep -q 'embed endpoint' && break; sleep 1; done
}
billed() { python3 -c 'import json,sys
t=0
for l in open(sys.argv[2]):
  r=json.loads(l); t+= r["tokens"] if r.get("status")==200 else 0
print(f"{t*float(sys.argv[1]):.8f}")' "$PRICE" "$1"; }
newwin() { export W=$D/w-hole-$1; DK run --rm -v "$D":/d --entrypoint rm "$BUNIMG" -rf "/d/w-hole-$1" 2>/dev/null || true
  mkdir -p "$W"; printf 'GREEN_OID=%s\nM=rehearsal\n' "$GREEN" >"$W/state.env"; }
unembed() { q gbrain_v060 -c "update content_chunks set embedding = null where embedding is not null" >/dev/null; }
maxusd_of() { sed -n 's/.*EMBED=started .* max_usd=\([0-9.]*\).*/\1/p' | tail -1; }
charged_of() { python3 -c 'import json,sys
t=0.0
for l in open(sys.argv[1]):
  l=l.strip()
  if l and json.loads(l)["run_id"]==sys.argv[2]: t+=float(json.loads(l)["charged_usd"])
print(f"{t:.8f}")' "$W/embed/ledger.jsonl" "$1"; }

step "L1 launcher killed between the container start and the meta write"
DK rm -f "$N" >/dev/null 2>&1; unembed; mock_up l1; newwin l1
o=$(T85_DIE_AFTER_RUN=1 $EL start 2>&1); echo "launcher rc=$? (137 = killed)"; printf '%s\n' "$o" | grep -E 'start run|REFUSED' | sed 's/^/  /'
R1=$(ls "$W/embed/runs" | head -1); echo "run dir $R1: meta.json $( [ -e "$W/embed/runs/$R1/meta.json" ] && cat "$W/embed/runs/$R1/meta.json" | tr -d '\n ' | cut -c1-160 || echo ABSENT)"
DK wait "$N" >/dev/null; B1=$(billed "$L/l1.jsonl"); echo "the killed run finished; mock billed \$$B1 ($(grep -c . "$L/l1.jsonl") calls)"
o=$($EL start 2>&1); printf '%s\n' "$o" | grep -E 'SETTLED|start run|EMBED=|REFUSED' | cut -c1-260 | sed 's/^/  /'
M2=$(printf '%s\n' "$o" | maxusd_of); C1=$(charged_of "$R1" 2>/dev/null || echo 0)
echo "ledger charged run $R1 \$$C1; second start --max-usd ${M2:-none} (CAP $CAP)"
python3 -c "import sys; c,b,m,cap=float('$C1'),float('$B1'),float('${M2:-0}'),float('$CAP'); sys.exit(0 if b>0 and c>=b*0.999 and abs(m-(cap-c))<1e-5 else 1)" \
  && ok "L1 killed run charged \$$C1 >= mock billed \$$B1; --max-usd $M2 = CAP - charged" \
  || bad "L1 killed run charged \$$C1 (mock billed \$$B1); --max-usd ${M2:-none} (want CAP - billed = $(python3 -c "print(f'{$CAP-$B1:.6f}')"))"
DK wait "$N" >/dev/null 2>&1; $EL settle 2>&1 | grep -E 'LEDGER' | sed 's/^/  /'

step "L2 run dir with an audit directory and no meta.json (the launcher died before the meta write)"
DK rm -f "$N" >/dev/null 2>&1; newwin l2; mkdir -p "$W/embed/runs/20990101T000000Z/audit"
printf '%s\n' '{"event":"reserve","reservation":"r1","projected_cost_usd":0.004}' '{"event":"record","reservation":"r1","actual_cost_usd":0.003,"input_tokens":23077}' \
  '{"event":"reserve","reservation":"r2","projected_cost_usd":0.002}' >"$W/embed/runs/20990101T000000Z/audit/budget.jsonl"
unembed; mock_up l2; o=$($EL start 2>&1); printf '%s\n' "$o" | grep -E 'SETTLED|EMBED=|REFUSED' | cut -c1-260 | sed 's/^/  /'
M=$(printf '%s\n' "$o" | maxusd_of)
[ "$(charged_of 20990101T000000Z 2>/dev/null)" = 0.00500000 ] && [ "$M" = 0.055000 ] \
  && ok "L2 audit-only run charged \$0.005 (record 0.003 + open reservation 0.002); --max-usd $M" \
  || bad "L2 audit-only run: charged $(charged_of 20990101T000000Z 2>/dev/null), --max-usd ${M:-none} (want 0.005, 0.055000)"
DK wait "$N" >/dev/null 2>&1; $EL settle >/dev/null 2>&1

step "L3 a run dir with neither meta.json nor an audit directory: start refuses"
DK rm -f "$N" >/dev/null 2>&1; newwin l3; mkdir -p "$W/embed/runs/20990101T000001Z"
o=$($EL start 2>&1); rc=$?; printf '%s\n' "$o" | grep -E 'REFUSED|EMBED=|cannot account' | cut -c1-260 | sed 's/^/  /'
[ $rc != 0 ] && ! printf '%s\n' "$o" | grep -q 'EMBED=started' && ! DK inspect "$N" >/dev/null 2>&1 \
  && ok "L3 start refused (rc $rc), nothing started" || bad "L3 start rc $rc (want a refusal and no container)"

DK rm -f "$EP" "$N" >/dev/null 2>&1
echo; [ $FAIL = 0 ] && echo "RESULT r-embed-ledger-hole PASS" || echo "RESULT r-embed-ledger-hole FAIL"
exit $FAIL
