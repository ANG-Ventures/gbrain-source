#!/bin/bash
# t85/v3.2/r-green-fixture.sh (rehearsal, ace-media): a small v0.60 green for the launcher and cutover rehearsals:
# database gbrain_v060 = a FRESH v0.60 init (schema 344) plus N synthetic pages put by v0.60's own CLI with no key,
# so their chunks are stale (no vector) until an embed run. Synthetic text only; no corpus content.
# Usage: r-green-fixture.sh [pages=60]
. "$(dirname "$0")/lib.sh"
N=${1:-60}
q postgres -c "select 'terminated', count(pg_terminate_backend(pid)) from pg_stat_activity where datname='gbrain_v060' and pid<>pg_backend_pid()" >/dev/null
q postgres -c "drop database if exists gbrain_v060" -c "create database gbrain_v060" >/dev/null
GHF=$D/gh-fix; mkdir -p "$GHF"; chmod 777 "$GHF"
DK run --rm --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" -e HOME=/tmp -e GBRAIN_HOME=/gh \
  -e GBRAIN_TELEMETRY=off -v "$APP":/app:ro -v "$GHF":/gh -w /app "$BUNIMG" bun src/cli.ts init --non-interactive \
  --url "postgresql://gbrain@127.0.0.1:5432/gbrain_v060?sslmode=disable" --embedding-model openai:text-embedding-3-large \
  --embedding-dimensions 1536 --skip-embed-check --db-only >"$D/logs/fixture-init.log" 2>&1 || { echo "init rc=$?"; tail -5 "$D/logs/fixture-init.log"; exit 1; }
echo "fixture_version $(q gbrain_v060 -c "select value from config where key='version'")"
mkdir -p "$D/fixture"
python3 - "$D/fixture" "$N" <<'PY'
import os, sys, random
d, n = sys.argv[1], int(sys.argv[2]); random.seed(85)
W = "alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima mike november oscar papa quebec romeo sierra tango uniform victor whiskey xray yankee zulu".split()
for i in range(n):
    paras = []
    for p in range(14):
        paras.append(" ".join(random.choice(W) for _ in range(120)) + ".")
    open(os.path.join(d, f"p{i:03d}.md"), "w").write(f"---\ntitle: t85 fixture page {i}\n---\n\n# Fixture {i}\n\n" + "\n\n".join(paras) + "\n")
PY
fails=0
for f in "$D"/fixture/p*.md; do
  s=t85-fixture/$(basename "$f" .md)
  GH=$GHF AS=gbrain appi gbrain_v060 src/cli.ts put "$s" <"$f" >/dev/null 2>>"$D/logs/fixture-put.log" || fails=$((fails+1))
done
echo "fixture_put_failures $fails"
q gbrain_v060 -c "select 'fixture', count(distinct page_id) pages, count(*) chunks, count(embedding) with_vector from content_chunks"
