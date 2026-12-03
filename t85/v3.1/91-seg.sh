#!/bin/bash
# t85/v3.1/91-seg.sh: rehearsal segment runner used after the item-4 experiment (t_bb653184):
#   soak048  v0.48 serve + serve --http as the owner on fenced blue (61-serve-soak.py SIDE=048)
#   regreen  terminate leftover sessions on green, re-restore green WITHOUT the exclusion (RUNBOOK v3.1 step 5 as
#            written = v3's), then build it (30-green.sh)
# Usage: 91-seg.sh soak048|regreen
. "$(dirname "$0")/lib.sh"
V3=$(dirname "$0")
case $1 in
soak048) printf '\n%s ===== W3s v0.48 serve + serve --http as the owner on fenced blue: %s s idle + 2x%s searches\n' "$(date -Is)" "${SOAK_IDLE:-120}" "${SOAK_N:-10}"
  SIDE=048 python3 "$V3/61-serve-soak.py" gbrain "${SOAK_IDLE:-120}" "${SOAK_N:-10}" ;;
regreen) printf '\n%s ===== W5b green re-restore, step 5 as written (index kept in the restore)\n' "$(date -Is)"
  qo postgres -c "select 'terminated', count(pg_terminate_backend(pid)) from pg_stat_activity where datname='gbrain_v060' and pid<>pg_backend_pid()"
  sleep 3
  EXCLUDE_HNSW=0 bash "$V3/32-green-restore.sh" gbrain_v060
  echo "green_fp_equals_blue $( [ "$(qo gbrain_v060 -c "select count(*)||' '||md5(string_agg(source_id||'/'||slug||':'||coalesce(content_hash,''), ',' order by source_id, slug)) from pages where deleted_at is null")" = "$(cat "$D/e2e/BLUE_FP")" ] && echo yes || echo NO )"
  printf '\n%s ===== W6 build green: v0.60s own rebuild (30-green.sh), as gbrain\n' "$(date -Is)"
  bash "$V3/30-green.sh" gbrain_v060 ;;
*) echo "usage: $0 soak048|regreen"; exit 2 ;;
esac
