#!/bin/bash
# t_85e7b5f0: retrieval A/B arm. usage: t85_ab.sh <old|new> <pass-label>
# Runs `gbrain search <q> --limit 5 --json` for each sec/q/NN.txt against the scratch copy (127.0.0.1:25433),
# writing sec/ab/<ver>-<pass>/NN.json + NN.ms. Network host: the query embedding goes to OpenAI, the rerank to the
# local relay (127.0.0.1:18085 -> zerank-native on ACE-AI).
set -u
S=/srv/ci/scratch/t_85e7b5f0
VER=$1; PASS=$2; PORT=${3:-25433}
IMG=oven/bun:1.4.4-debian; [ "$VER" = old ] && IMG=oven/bun:1.3.10-debian
OUT=$S/sec/ab/$VER-$PASS; mkdir -p "$OUT"
docker run --rm --network host -u $(id -u):$(id -g) -e HOME=/tmp -e GBRAIN_HOME=/gh \
  -e DATABASE_URL=postgresql://gbrain:t85scratch@127.0.0.1:$PORT/gbrain \
  -e OPENAI_API_KEY_FILE=/sec/openai-key \
  -v $S/$VER:/app:ro -v $S/gh-$VER:/gh -v $S/sec:/sec -w /app $IMG bash -c '
  export OPENAI_API_KEY="$(cat /sec/openai-key)"; unset OPENAI_API_KEY_FILE GBRAIN_DATABASE_URL
  for f in /sec/q/*.txt; do n=$(basename $f .txt)
    s=$(date +%s%N); bun src/cli.ts search "$(cat $f)" --limit 5 --json > /sec/ab/'"$VER-$PASS"'/$n.json 2> /sec/ab/'"$VER-$PASS"'/$n.err; rc=$?
    e=$(date +%s%N); echo "$(( (e-s)/1000000 )) rc=$rc" > /sec/ab/'"$VER-$PASS"'/$n.ms
  done'
