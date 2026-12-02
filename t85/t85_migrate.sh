#!/bin/bash
# t_85e7b5f0: rehearse the upgrade on scratch copy A (no internet: internal docker network t85-int only).
# usage: t85_migrate.sh <label> [extra apply-migrations args]
set -u
S=/srv/ci/scratch/t_85e7b5f0
L=$1; shift
mkdir -p $S/mig
start=$(date +%s)
docker run --rm --network t85-int -u $(id -u):$(id -g) -e HOME=/tmp -e GBRAIN_HOME=/gh \
  -e DATABASE_URL=postgresql://gbrain:t85scratch@t85-pg-a:5432/gbrain?sslmode=disable \
  -v $S/new:/app:ro -v $S/gh-new:/gh -w /app oven/bun:1.4.4-debian \
  bash -c 'unset GBRAIN_DATABASE_URL; bun src/cli.ts "$@" 2>&1; echo "EXIT=$?"' _ "$@" \
  | python3 -u -c 'import sys,time
t0=time.time()
for l in sys.stdin: sys.stdout.write("%8.1f %s" % (time.time()-t0, l)); sys.stdout.flush()' > $S/mig/$L.log
end=$(date +%s)
echo "label=$L seconds=$((end-start)) $(grep -o 'EXIT=[0-9]*' $S/mig/$L.log | tail -1)" >> $S/mig/receipts.txt
