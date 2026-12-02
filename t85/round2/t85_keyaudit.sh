#!/bin/bash
# t_85e7b5f0: account for every use of the (now deleted) OpenAI key copy: which scripts read it, how many searches ran.
cd /srv/ci/scratch/t_85e7b5f0 || exit 1
echo "scripts naming the key file or OPENAI_API_KEY:"
for f in *.sh new/t85_*.ts; do grep -l -e 'openai-key' -e 'OPENAI_API_KEY' "$f" 2>/dev/null; done
echo "arms:"
for d in sec/ab/* sec/qsmoke; do
  echo "$d files=$(ls "$d" | wc -l) ms=$(ls "$d"/*.ms 2>/dev/null | wc -l) json=$(ls "$d"/*.json 2>/dev/null | wc -l) rc0=$(cat "$d"/*.ms 2>/dev/null | grep -c 'rc=0')"
done
echo "queries: $(ls sec/q | wc -l) files, $(cat sec/q/*.txt | wc -c) bytes, $(cat sec/q/*.txt | wc -w) words"
ls -la sec/qsmoke
echo "query_cache rows (copy B, written by the old-build searches): $(sudo -n docker exec t85-pg-b psql -X -At -U gbrain -d gbrain -c 'select count(*), count(embedding) from query_cache')"
