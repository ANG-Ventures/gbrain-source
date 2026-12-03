#!/bin/bash
# t85/v3.2/r-embed-tests.sh (rehearsal, ace-media, MOCK ONLY: 0 metered calls): embed-launch.sh against the fixture
# green (r-green-fixture.sh) and the loopback mock (52-embed-endpoint.ts MODE=mock, 0 real calls).
# Dollar amounts are the launcher's own at gbrain's price for openai:text-embedding-3-large ($0.13 / M tokens); the
# fixture is ~1/5000 of the live population, so CAP and the $1 floor are scaled the same way (T85_MIN_LEFT).
#   T0  the LIVE expectation passes the preflight on a clean config (api.openai.com, no override): no call is made
#   T1  wrong database by OID (receipt GREEN_OID = blue's)            -> refused, nothing started, 0 mock calls
#   T2  wrong database by name (EMBED_DB=gbrain)                       -> refused, nothing started, 0 mock calls
#   T3  wrong endpoint: OPENAI_BASE_URL elsewhere                      -> refused; T3b: default endpoint vs mock -> refused
#   T3c LIVE expectation with config.json provider_base_urls.openai planted -> refused
#   T4  stop and resume: run 1 stopped by `docker stop`, run 2 gets max-usd = CAP - charged(run 1), finishes; stale 0
#   T5  cap reached mid-run, resume: runs until the ledger refuses; total charged <= CAP and mock-billed <= CAP
#   T5c control: the bare CLI rerun with the SAME --max-usd (v3.1's recipe) bills over the cap
. "$(dirname "$0")/lib.sh"
set +e +o pipefail   # a harness: every refusal is an expected outcome, read from its output
V=$(cd "$(dirname "$0")" && pwd)
embed_home           # GH = a scratch GBRAIN_HOME with the rendered config, for the dry-run readbacks
L=$D/logs/embed32; mkdir -p "$L" "$D/sec"; chmod 777 "$L"
PRICE=0.00000013
export T85_REHEARSAL=1 T85_DOCKER_SUDO=1 PGC=$PG EMBED_IMAGE=$BUNIMG EMBED_NET="container:$PG" EMBED_DBHOST=127.0.0.1
export EMBED_MOCK_URL=http://127.0.0.1:8090/v1 PW_FILE=$D/sec/pw CFG_FILE=$D/sec/config.json
export EMBED_XARGS="-u $(id -u):$(id -g) -v $APP:/app:ro"
echo dummy-trust-auth >"$PW_FILE"; chmod 644 "$PW_FILE"
cfg() {  # config.json as the live render (env.schema.toml), optionally with an openai base URL planted
  python3 - "$CFG_FILE" "${1:-}" <<'PY'
import json,sys
c={"engine":"postgres","embedding_model":"openai:text-embedding-3-large","embedding_dimensions":1536,"schema_pack":"gbrain-base-v2","mcp":{"publish_skills":True},"self_upgrade":{"mode":"off","mode_prompted":True},"link_resolution":{"global_basename":True},"provider_base_urls":{"llama-server-reranker":"http://rerank-proxy:18085/v1"}}
if sys.argv[2]: c["provider_base_urls"]["openai"]=sys.argv[2]
json.dump(c,open(sys.argv[1],"w"))
PY
  chmod 644 "$CFG_FILE"
}
cfg
BLUE=$(q postgres -c "select oid from pg_database where datname='gbrain'"); GREEN=$(q postgres -c "select oid from pg_database where datname='gbrain_v060'")
EP=$CARD-embed-ep
mock_up() {  # $1 log name, $2 DELAY_MS
  DK rm -f "$EP" >/dev/null 2>&1 || true; rm -f "$L/$1.jsonl"
  DK run -d --name "$EP" --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" -e MODE=mock -e PORT=8090 \
    -e "LOG=/out/$1.jsonl" -e "DELAY_MS=${2:-0}" -v "$APP":/app:ro -v "$V":/v3:ro -v "$L":/out \
    "$BUNIMG" bun /v3/52-embed-endpoint.ts >/dev/null
  for _ in $(seq 30); do DK logs "$EP" 2>&1 | grep -q 'embed endpoint' && break; sleep 1; done
}
calls() { [ -e "$L/$1.jsonl" ] && grep -c . "$L/$1.jsonl" || echo 0; }
billed() { python3 -c 'import json,sys
t=0
for f in sys.argv[2:]:
  try:
    for l in open(f): r=json.loads(l); t+= r["tokens"] if r.get("status")==200 else 0
  except FileNotFoundError: pass
print(f"tokens={t} usd={t*float(sys.argv[1]):.8f}")' "$PRICE" "$@"; }
newwin() {  # a fresh window dir (fresh ledger) with the receipt the launcher reads
  export W=$D/w-embed-$1; DK run --rm -v "$D":/d --entrypoint rm "$BUNIMG" -rf "/d/w-embed-$1" 2>/dev/null || true
  mkdir -p "$W"; printf 'BLUE_OID=%s\nGREEN_OID=%s\nM=rehearsal\n' "$BLUE" "${2:-$GREEN}" >"$W/state.env"
}
stale() { AS=gbrain app gbrain_v060 src/cli.ts embed --stale --dry-run --json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); d=d.get("data",d); print("would_embed", d.get("would_embed"), "failures", d.get("failures"))'; }
vec() { q gbrain_v060 -c "select count(*)||' chunks, '||count(embedding)||' with vector' from content_chunks"; }
no_container() { DK inspect gbrain-t155-embed >/dev/null 2>&1 && echo "container: PRESENT (bad)" || echo "container: none started"; }
step() { printf '\n%s ===== %s\n' "$(date -Is)" "$*"; }
EL="bash $V/embed-launch.sh"

step "fixture: blue oid $BLUE, green oid $GREEN; $(vec)"; stale

step "T0 LIVE expectation, clean config: preflight only (no key, no call)"
newwin t0; T85_EXPECT_LIVE=1 $EL preflight 2>&1 | grep -E 'PREFLIGHT|database|endpoint|REFUSED'

step "T1 wrong database by OID (receipt GREEN_OID = blue's $BLUE)"
mock_up t1; newwin t1 "$BLUE"; CAP=0.03 T85_MIN_LEFT=0.0003 $EL start 2>&1 | grep -E 'PREFLIGHT|REFUSED|EMBED=' ; no_container; echo "mock calls $(calls t1)"

step "T2 wrong database by name (EMBED_DB=gbrain, blue)"
newwin t2; EMBED_DB=gbrain CAP=0.03 T85_MIN_LEFT=0.0003 $EL start 2>&1 | grep -E 'PREFLIGHT|REFUSED|EMBED=' ; no_container; echo "mock calls $(calls t1)"

step "T3 wrong endpoint: OPENAI_BASE_URL=http://127.0.0.1:8091/v1 (expected: the mock)"
newwin t3; T85_TEST_BASE_URL=http://127.0.0.1:8091/v1 CAP=0.03 T85_MIN_LEFT=0.0003 $EL start 2>&1 | grep -E 'PREFLIGHT|REFUSED|EMBED=|endpoint'; no_container; echo "mock calls $(calls t1)"
step "T3b no base URL (gbrain's default, api.openai.com) while the mock is expected"
T85_TEST_BASE_URL= CAP=0.03 T85_MIN_LEFT=0.0003 $EL start 2>&1 | grep -E 'PREFLIGHT|REFUSED|EMBED=|endpoint'; no_container
step "T3c LIVE expectation, config.json provider_base_urls.openai planted"
cfg http://198.51.100.7/v1; T85_EXPECT_LIVE=1 $EL preflight 2>&1 | grep -E 'PREFLIGHT|REFUSED|endpoint'; cfg
step "T3d the start refuses T85_EXPECT_LIVE (a rehearsal never calls the provider)"
T85_EXPECT_LIVE=1 $EL start 2>&1 | grep -E 'REFUSED'; no_container; echo "mock calls after T1..T3 $(calls t1)"

step "T4 stop and resume (CAP 0.06; mock latency 4000 ms so the stop lands with requests in flight)"
q gbrain_v060 -c "update content_chunks set embedding = null where embedding is not null" >/dev/null; echo "reset: $(vec)"
mock_up t4 4000; newwin t4
CAP=0.06 T85_MIN_LEFT=0.0003 $EL start 2>&1 | grep -E 'PREFLIGHT=|EMBED='
sleep 12; DK stop -t 30 gbrain-t155-embed >/dev/null; echo "stopped run 1 after 12 s; $(vec)"
CAP=0.06 $EL settle 2>&1 | grep -E 'SETTLED|LEDGER'
CAP=0.06 T85_MIN_LEFT=0.0003 $EL start 2>&1 | grep -E 'PREFLIGHT=|EMBED=|removed'
CAP=0.06 $EL wait 2>&1 | grep -E 'SETTLED|LEDGER'
echo "run dirs: $(ls "$W/embed/runs" | tr '\n' ' ')  logs kept: $(ls "$W"/embed/runs/*/container.log | wc -l)"
echo "$(vec)"; stale; echo "mock billed $(billed "$L/t4.jsonl")"
for r in "$W"/embed/runs/*/out/result.json; do echo "result $(basename "$(dirname "$(dirname "$r")")"): $(head -c 300 "$r" | tr '\n' ' ')"; done

step "T5 cap reached mid-run (CAP 0.027: above gbrain's up-front estimate, below what the run really costs), then resume"
q gbrain_v060 -c "update content_chunks set embedding = null where embedding is not null" >/dev/null; echo "$(vec)"; stale
mock_up t5 0; newwin t5
for fl in 0.0001 0.0001 0.002; do   # run 1 hits the cap; resume 1: gbrain refuses (estimate > what is left, $0); resume 2: the floor refuses
  o=$(CAP=0.027 T85_MIN_LEFT=$fl $EL start 2>&1) || true
  printf '%s\n' "$o" | grep -E 'EMBED=|REFUSED'
  printf '%s\n' "$o" | grep -q 'EMBED=started' || continue
  CAP=0.027 $EL wait 2>&1 | grep -E 'SETTLED|LEDGER'
  r=$(ls -d "$W"/embed/runs/*/ | tail -1); grep -ho 'cost_cap_exceeded[^.]*\|reason: cost_cap[^;]*' "$r/container.log" | head -2
done
echo "$(vec)"; echo "mock billed $(billed "$L/t5.jsonl")"
for r in "$W"/embed/runs/*/out/result.json; do echo "result $(basename "$(dirname "$(dirname "$r")")"): $(python3 -c 'import json,sys; t=open(sys.argv[1]).read(); d=json.loads(t[t.find("{"):]) if "{" in t else {}; d=d.get("data",d); print({k:d.get(k) for k in ("embedded","reason","cap_usd","spent_usd","remaining_stale")})' "$r" 2>/dev/null)"; done

step "T5c control: v3.1's recipe, the bare CLI with the SAME --max-usd 0.027 twice"
q gbrain_v060 -c "update content_chunks set embedding = null where embedding is not null" >/dev/null
mock_up t5c 0; embed_home
for i in 1 2; do rc=0; XARGS="-e OPENAI_BASE_URL=http://127.0.0.1:8090/v1 -e OPENAI_API_KEY=sk-mock" app gbrain_v060 src/cli.ts embed --stale --catch-up --max-usd 0.027 >"$L/t5c-$i.out" 2>"$L/t5c-$i.err" || rc=$?; echo "bare run $i rc=$rc"; done
echo "$(vec)"; echo "mock billed $(billed "$L/t5c.jsonl") (cap 0.027)"; for i in 1 2; do echo "bare run $i: $(grep -o 'stopped (reason: cost_cap)[^;]*' "$L/t5c-$i.out" "$L/t5c-$i.err" | head -1) $(grep -o 'cost_cap_exceeded[^.]*' "$L/t5c-$i.err" | head -1)"; done
DK rm -f "$EP" gbrain-t155-embed >/dev/null 2>&1 || true
