#!/bin/bash
# t_85e7b5f0: post-carry checks on copy E. No provider key is present: nothing metered can run.
set -u
S=/srv/ci/scratch/t_85e7b5f0; O=$S/carry; cd $S
U=$(grep -oE "U='[^']+'" t85_mitig.sh | head -1 | sed -E "s/^U='//; s/'$//")
t0=$(date +%s)
sudo -n docker run --rm --network t85-int -u 1000:1000 -e HOME=/tmp -e GBRAIN_HOME=/gh -e "DATABASE_URL=$U" \
  -v $S/new:/app -v $S/gh-new:/gh -w /app oven/bun:1.4.4-debian bun src/cli.ts embed --stale --dry-run --json \
  > $O/embed-dryrun.json 2> $O/embed-dryrun.err
echo "embed-dryrun rc=$? s=$(( $(date +%s)-t0 ))"
python3 -c "import json;d=json.load(open('$O/embed-dryrun.json'));print({k:d.get(k) for k in ('would_embed','total_chunks','would_restamp','failures')})"
sudo -n docker exec t85-pg-e psql -X -At -U gbrain -d gbrain -c "select count(*), coalesce(sum(token_count),0) from content_chunks where embedding is null"
echo "--- vector A/B: 21 query_cache queries, HNSW"; QSET=cache bash $S/t85_vec_ab.sh | tail -1
echo "--- vector A/B: 21 query_cache queries, exact"; QSET=cache EXACT=1 bash $S/t85_vec_ab.sh | tail -1
echo "--- vector A/B: 200 random chunk vectors, HNSW"; QSET=random bash $S/t85_vec_ab.sh | tail -1
echo "--- cutover probe (v0.60 serve on copy E)"; python3 $S/t85_serve_time.py $S/sec/q/00.txt 3
