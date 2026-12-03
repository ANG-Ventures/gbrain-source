#!/bin/bash
# t85/v3.1/60-score-ab.sh: step 6 measurement. The same 20 fixed operator-written queries (no row text) on blue with the
# v0.48 build and on green with the v0.60 build, keyword arm only (no embedding key exists here, no reranker reachable:
# --network container:<pg>, which has no route out). Prints only per-query counts and score fields.
. "$(dirname "$0")/lib.sh"
B=${1:-gbrain}; G=${2:-gbrain_v060}
QS=("gbrain upgrade" "mem0 recall" "claude relay pool" "home assistant automation" "kanban worker" "prism review"
    "incident review prism" "nightly sync" "backup restic" "standby swap" "reranker zerank" "doorbell camera"
    "media library" "voice satellite" "cron alert" "deploy parity" "oauth client" "fleet nas" "capture router" "daily digest")
run() {  # build-dir db label
  local appdir=$1 db=$2 label=$3
  for qq in "${QS[@]}"; do
    out=$(APP=$appdir app "$db" src/cli.ts search "$qq" --limit 8 --json 2>/dev/null || true)
    printf '%s' "$out" | python3 -c '
import json,sys
label,q=sys.argv[1],sys.argv[2]
raw=sys.stdin.read()
try:
    i=0 if raw.startswith("[") else raw.find("\n[")+1   # stdout may open with a "[gbrain] ..." notice line
    d=json.loads(raw[i:])
except Exception as e:
    print(label, repr(q), "unparsed", len(raw)); sys.exit()
rows=d if isinstance(d,list) else d.get("results",[])
f=lambda v: None if v is None else round(float(v),3)
print(label, repr(q), len(rows), "score", [f(r.get("score")) for r in rows], "fused", [f(r.get("fused_score")) for r in rows],
      "rerank", [f(r.get("rerank_score")) for r in rows][:3], "keys", sorted(set(k for r in rows for k in r if "score" in k)))
' "$label" "$qq"
  done
}
run "$D/app048" "$B" v048
run "$D/app" "$G" v060
