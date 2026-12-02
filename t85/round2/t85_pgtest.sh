#!/bin/bash
# t_85e7b5f0: run bun test files of the PR checkout against a scratch pgvector on ci-box.
# usage: t85_pgtest.sh <label> [ENV=VAL ...] -- <test files...>
set -u
S=/srv/ci/scratch/t_85e7b5f0-cibox; NET=t85ci-net; PG=t85ci-pg
LABEL=$1; shift; ENVS=()
while [ $# -gt 0 ] && [ "$1" != -- ]; do ENVS+=(-e "$1"); shift; done; shift
sudo -n docker network inspect $NET >/dev/null 2>&1 || sudo -n docker network create $NET >/dev/null
if ! sudo -n docker ps --format '{{.Names}}' | grep -qx $PG; then
  sudo -n docker run -d --name $PG --network $NET -e POSTGRES_USER=gbrain_test -e POSTGRES_PASSWORD=gbrain_test \
    -e POSTGRES_DB=gbrain_test pgvector/pgvector:pg16 >/dev/null
  for i in $(seq 60); do sudo -n docker exec $PG pg_isready -U gbrain_test >/dev/null 2>&1 && break; sleep 1; done
fi
sudo -n docker run --rm --network $NET -u $(id -u):$(id -g) -e HOME=/tmp -e CI=1 \
  -e DATABASE_URL=postgres://gbrain_test:gbrain_test@$PG:5432/gbrain_test?sslmode=disable -e GBRAIN_TEST_ALLOW_DATABASE_URL=1 \
  ${ENVS[@]+"${ENVS[@]}"} -v $S/${SRC:-pr}:/app -w /app t85ci/bun-git:1.4.4 bun test --timeout 240000 "$@" > $S/pgtest-$LABEL.log 2>&1
echo "rc=$? $(grep -E '^ *[0-9]+ (pass|fail)' $S/pgtest-$LABEL.log | tr -s ' \n' ' ')"
