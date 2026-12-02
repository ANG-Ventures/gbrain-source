#!/bin/bash
# t_85e7b5f0: exact row count + size of every user table in a scratch copy. usage: t85_counts.sh <container> <out.tsv>
C=$1; OUT=$2
docker exec $C psql -X -At -U gbrain -d gbrain -c "select tablename from pg_tables where schemaname='public' order by 1" | while read -r t; do
  n=$(docker exec $C psql -X -At -U gbrain -d gbrain -c "select count(*) from public.\"$t\"")
  s=$(docker exec $C psql -X -At -U gbrain -d gbrain -c "select pg_total_relation_size('public.\"$t\"')")
  printf '%s\t%s\t%s\n' "$t" "$n" "$s"
done > "$OUT"
docker exec $C psql -X -At -U gbrain -d gbrain -c "select 'schema_version', value from config where key='version'" >> "$OUT"
docker exec $C psql -X -At -U gbrain -d gbrain -c "select 'db_bytes', pg_database_size('gbrain')" >> "$OUT"
