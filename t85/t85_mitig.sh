#!/bin/bash
# t_85e7b5f0: mitigation rehearsal on copy E: schema migrate -> stamp legacy vector provenance -> drain -> count vectors.
set -u
S=/srv/ci/scratch/t_85e7b5f0; O=$S/mitig; mkdir -p $O; : > $O/run.log
U='postgresql://gbrain:t85scratch@t85-pg-e:5432/gbrain?sslmode=disable'
run() { docker run --rm --network t85-int -u $(id -u):$(id -g) -e HOME=/tmp -e GBRAIN_HOME=/gh -e "DATABASE_URL=$U" \
  -v $S/new:/app -v $S/gh-new:/gh -w /app oven/bun:1.4.4-debian "$@"; }
q() { docker exec t85-pg-e psql -X -At -U gbrain -d gbrain -c "$1"; }
t0=$(date +%s); run bun src/cli.ts init --migrate-only --non-interactive > $O/migrate.out 2>&1; echo "migrate rc=$? s=$(( $(date +%s)-t0 ))" >> $O/run.log
echo "after-migrate vectors: $(q "select count(embedding) from content_chunks")" >> $O/run.log
t0=$(date +%s); run bun t85_stamp_legacy_vectors.ts > $O/stamp.out 2>&1; rc=$?; echo "stamp rc=$rc s=$(( $(date +%s)-t0 ))" >> $O/run.log; [ $rc = 0 ] || { echo ABORT >> $O/run.log; exit 1; }
echo "after-stamp: $(q "select count(embedding), count(embedding_input_hash) from content_chunks")" >> $O/run.log
t0=$(date +%s); run bun src/cli.ts projections drain --concurrency 8 > $O/drain.out 2>&1; echo "drain rc=$? s=$(( $(date +%s)-t0 ))" >> $O/run.log
echo "after-drain chunks/vectors/pending: $(q "select count(*), count(embedding), count(embedding_pending_since) from content_chunks")" >> $O/run.log
run bun src/cli.ts embed --stale --dry-run --json > $O/embed-dryrun.json 2>/dev/null; echo "embed dry-run rc=$?" >> $O/run.log
echo DONE >> $O/run.log
