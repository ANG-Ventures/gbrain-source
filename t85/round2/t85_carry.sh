#!/bin/bash
# t_85e7b5f0: carry legacy vectors over by text hash AFTER the v0.60 projection rebuild (copy E).
# Old vectors come from copy B (pre-upgrade, schema 147). A new chunk gets an old vector only when the same page has an
# old chunk with byte-identical chunk_text and the same chunk_source; then v0.60 provenance is stamped on it
# (t85_stamp_legacy_vectors.ts, title tier). No embedding API is called: no key is present in this environment.
set -u
S=/srv/ci/scratch/t_85e7b5f0; O=$S/carry; mkdir -p $O; : > $O/run.log
qe() { sudo -n docker exec -i t85-pg-e psql -X -At -v ON_ERROR_STOP=1 -U gbrain -d gbrain "$@"; }
qb() { sudo -n docker exec -i t85-pg-b psql -X -At -v ON_ERROR_STOP=1 -U gbrain -d gbrain "$@"; }
log() { echo "$(date -u +%FT%TZ) $*" >> $O/run.log; }
U=$(grep -oE "U='[^']+'" $S/t85_mitig.sh | head -1 | sed -E "s/^U='//; s/'$//")
log "before: $(qe -c "select count(*), count(embedding), count(embedding_pending_since) from content_chunks")"
if [ "$(qe -c "select to_regclass('t85_old_vec') is not null")" != t ]; then
  t0=$(date +%s)
  qe -c "create unlogged table t85_old_vec(page_id int, th text, src text, embedding vector(1536))"
  qb -c "copy (select page_id, md5(chunk_text), coalesce(chunk_source,''), embedding from content_chunks where embedding is not null) to stdout (format binary)" \
    | qe -c "copy t85_old_vec from stdin (format binary)"
  log "copy-old rc=${PIPESTATUS[0]}/${PIPESTATUS[1]} s=$(( $(date +%s)-t0 )) rows=$(qe -c 'select count(*) from t85_old_vec')"
  t0=$(date +%s); qe -c "create index on t85_old_vec(page_id, th, src)" >/dev/null; log "index s=$(( $(date +%s)-t0 ))"
else
  log "copy-old: reusing t85_old_vec ($(qe -c 'select count(*) from t85_old_vec') rows; copy measured 35 s + index 1 s in the first attempt)"
fi
# HNSW maintenance during a 970k-row UPDATE ran ~2,300 rows/min (~7 h): drop it, update, rebuild it in parallel.
t0=$(date +%s)
qe -c "drop index if exists idx_chunks_embedding"
log "drop-hnsw s=$(( $(date +%s)-t0 ))"
t0=$(date +%s)
qe -c "with o as (select distinct on (page_id, th, src) page_id, th, src, embedding from t85_old_vec order by page_id, th, src)
update content_chunks c set embedding=o.embedding, model='openai:text-embedding-3-large', embedded_text_hash=md5(c.chunk_text),
  embedded_at=now(), embedding_pending_since=null, embedding_input_hash=null
from o where c.embedding is null and c.page_id=o.page_id and md5(c.chunk_text)=o.th and coalesce(c.chunk_source,'')=o.src" > $O/update.out 2>&1
log "update rc=$? s=$(( $(date +%s)-t0 )) $(cat $O/update.out)"
t0=$(date +%s)
qe -c "set maintenance_work_mem='7GB'; set max_parallel_maintenance_workers=8; create index idx_chunks_embedding on public.content_chunks using hnsw (embedding vector_cosine_ops)" > $O/hnsw.out 2>&1
log "create-hnsw rc=$? s=$(( $(date +%s)-t0 )) $(tail -1 $O/hnsw.out)"
t0=$(date +%s)
sudo -n docker run --rm --network t85-int -u 1000:1000 -e HOME=/tmp -e GBRAIN_HOME=/gh -e "DATABASE_URL=$U" \
  -v $S/new:/app -v $S/gh-new:/gh -w /app oven/bun:1.4.4-debian bun t85_stamp_legacy_vectors.ts > $O/stamp.out 2>&1
log "stamp rc=$? s=$(( $(date +%s)-t0 )) $(tail -1 $O/stamp.out)"
log "after: $(qe -c "select count(*), count(embedding), count(embedding_input_hash), count(embedding_pending_since) from content_chunks")"
log "current-space: $(qe -c "select count(*) from content_chunks where embedding is not null and model='openai:text-embedding-3-large' and embedded_text_hash=md5(chunk_text) and vector_dims(embedding)=1536")"
t0=$(date +%s)
qe -c "vacuum analyze content_chunks" >/dev/null 2>&1
log "vacuum-analyze s=$(( $(date +%s)-t0 ))"
log DONE
