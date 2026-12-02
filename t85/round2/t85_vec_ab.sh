#!/bin/bash
# t_85e7b5f0: vector-arm A/B with NO embedding API call. Query vectors = the 21 query_cache embeddings on copy B, made
# by the earlier (already metered) old-build A/B. For each, top-10 nearest chunks by cosine on B (v0.48 vectors) and on
# E (v0.60 after rebuild + text-hash carry-over), keyed by (slug, md5(chunk_text)) because chunk ids differ.
set -u
# QSET=cache (default): query_cache embeddings; QSET=random: 200 chunk vectors of copy B picked by md5(id) order.
QSET=${QSET:-cache}
# EXACT=1: sequential scan (no HNSW), so both sides return the true top-k and only the data can differ.
EXACT=${EXACT:-0}; TAG=$QSET; SETS="set hnsw.ef_search=100;"
[ "$EXACT" = 1 ] && { TAG=$QSET-exact; SETS="set enable_indexscan=off; set enable_bitmapscan=off; set max_parallel_workers_per_gather=8;"; }
S=/srv/ci/scratch/t_85e7b5f0; O=$S/carry; K=${K:-10}
qe() { sudo -n docker exec -i t85-pg-e psql -X -At -v ON_ERROR_STOP=1 -U gbrain -d gbrain "$@"; }
qb() { sudo -n docker exec -i t85-pg-b psql -X -At -v ON_ERROR_STOP=1 -U gbrain -d gbrain "$@"; }
qe -c "drop table if exists t85_q; create unlogged table t85_q(qid text, emb vector(1536))"
if [ "$QSET" = random ]; then QSQL="select 'r'||id, embedding from content_chunks where embedding is not null order by md5(id::text) limit 200"
else QSQL="select id, embedding::vector from query_cache where embedding is not null order by id"; fi
qb -c "copy ($QSQL) to stdout (format binary)" | qe -c "copy t85_q from stdin (format binary)"
TOP="select q.qid, r.rk, r.slug, r.th from t85_q q cross join lateral (
  select row_number() over (order by c.embedding <=> q.emb) rk, p.slug, md5(c.chunk_text) th
  from content_chunks c join pages p on p.id=c.page_id where c.embedding is not null
  order by c.embedding <=> q.emb limit $K) r order by 1,2"
# B needs the same query table
qb -c "drop table if exists t85_q; create unlogged table t85_q(qid text, emb vector(1536))"
qb -c "insert into t85_q $QSQL"
for side in b e; do
  t0=$(date +%s%N)
  q$side -q -c "$SETS $TOP" > $O/ab-$TAG-$side.tsv
  echo "$side rc=$? ms=$(( ($(date +%s%N)-t0)/1000000 )) rows=$(wc -l < $O/ab-$TAG-$side.tsv)"
done
python3 - "$O/ab-$TAG-b.tsv" "$O/ab-$TAG-e.tsv" "$K" <<'EOF'
import sys, collections
def load(p):
    d = collections.defaultdict(list)
    for line in open(p):
        f = line.rstrip('\n').split('|')
        if len(f) != 4: continue
        qid, rk, slug, th = f
        d[qid].append((slug, th))
    return d
b, e, k = load(sys.argv[1]), load(sys.argv[2]), int(sys.argv[3])
over, top1, pages = [], 0, []
for qid in sorted(b):
    ob, oe = b[qid], e.get(qid, [])
    over.append(len(set(ob) & set(oe)))
    top1 += bool(oe) and ob[0] == oe[0]
    pages.append(len({s for s, _ in ob} & {s for s, _ in oe}))
    print(f"{qid[:12]} overlap@{k}={over[-1]} same_pages={pages[-1]} top1_same={bool(oe) and ob[0]==oe[0]} new_nonempty={len(oe)>0}")
n = len(over)
print(f"SUMMARY queries={n} mean_overlap@{k}={sum(over)/n:.2f} identical_top{k}={sum(o==k for o in over)} top1_same={top1}/{n} mean_same_pages={sum(pages)/n:.2f} new_nonempty={sum(len(e.get(q,[]))>0 for q in b)}/{n}")
EOF
