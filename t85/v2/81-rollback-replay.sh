#!/bin/bash
# t85/v2/81-rollback-replay.sh: after a rollback (green renamed away, blue back as `gbrain`), replay every page that
# green took as a DB-only write since <since> (the fence lift): read on green with the v0.60 build (`get --view
# markdown`), write on blue with the v0.48 build (`put`), or `delete` it on blue when green deleted it. Then prove
# each ledger page is the same on both sides (live or not; title + body hash). Disk-backed writes need no replay: they
# sit in the brain repo and blue's next nightly sync imports them.
# usage: 81-rollback-replay.sh <green_db> <blue_db> <since ISO>
. "$(dirname "$0")/lib.sh"
G=$1; B=$2; SINCE=$3; A048=$D/app048; A060=$D/app
q postgres -c "alter database $G with allow_connections true" >/dev/null
# R2 lifts blue's fence before replaying into it (RUNBOOK R1/R2): blue takes writes again from here
if [ "$(q "$B" -c "select count(*) from pg_trigger where tgname='t85_maintenance_fence'")" != 0 ]; then
  echo "blue fence off before replay: $(q "$B" -c "select t85_fence_off()") tables"
fi
mapfile -t L < <(q "$G" -c "select slug||'|'||(deleted_at is not null)::text from pages where source_id='default' and (updated_at > '$SINCE' or deleted_at > '$SINCE') order by slug")
echo "replay ledger: ${#L[@]} page(s) since $SINCE"
for row in "${L[@]}"; do
  slug=${row%|*}; del=${row#*|}
  if [ "$del" = true ]; then APP=$A048 app "$B" src/cli.ts delete "$slug" >/dev/null 2>&1 || true; echo "  delete $slug"
  else
    md=$(APP=$A060 app "$G" src/cli.ts get "$slug" --include-content 2>/dev/null)   # round-trip markdown on stdout
    printf '%s' "$md" | APP=$A048 appi "$B" src/cli.ts put "$slug" >/dev/null; echo "  put    $slug ($(printf '%s' "$md" | wc -c) bytes)"
  fi
done
ok=0; bad=0
for row in "${L[@]}"; do
  slug=${row%|*}
  g=$(q "$G" -c "select coalesce(max(title||':'||md5(compiled_truth)),'absent') from pages where slug='$slug' and deleted_at is null")
  b=$(q "$B" -c "select coalesce(max(title||':'||md5(compiled_truth)),'absent') from pages where slug='$slug' and deleted_at is null")
  if [ "$g" = "$b" ]; then ok=$((ok+1)); else bad=$((bad+1)); echo "  MISMATCH $slug green=$g blue=$b"; fi
done
echo "replay check: $ok equal, $bad different"
q postgres -c "alter database $G with allow_connections false" >/dev/null
