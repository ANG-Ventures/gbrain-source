#!/bin/bash
# t85/v3/90-e2e.sh: ONE end-to-end rehearsal of RUNBOOK v3 on a fresh restore, in runbook order, every step with its
# readback. The pre-upgrade dump (restored by 00 as `gbrain`) stands in for live blue. The cluster runs with the live
# postgres settings, and is capped to the live container limits (2 CPUs, 14 GiB) from W1 on.
# Run in segments with STEPS="P1 P2 W1 ..." (default: all, in order); the log appends to $D/e2e/e2e.out.
. "$(dirname "$0")/lib.sh"
V3=$(dirname "$0"); E=$D/e2e; mkdir -p "$E"
step() { printf '\n%s ===== %s\n' "$(date -Is)" "$*"; }
fp() { "$@" -c "select count(*)||' '||md5(string_agg(source_id||'/'||slug||':'||coalesce(content_hash,''), ',' order by source_id, slug)) from pages where deleted_at is null"; }
ALL="P1 P2 W1 W2 W3 W3b W3c W4 W5 W5r W6 W7 W8 W9 W10 W11 W12 C1 C2 C3 R1 L1 L1b L2"
for s in ${STEPS:-$ALL}; do case $s in
P1) step "P1 pre-window reference: a fresh v0.60 init (database fresh), for the schema compare"
    OWNER=gbrain AS=gbrain bash "$V3/70-fresh.sh" ;;
P2) step "P2 pre-window baseline on blue (v0.48, role gbrain is still OID 10)"
    echo "blue_version $(OWNER=gbrain qo gbrain -c "select value from config where key='version'")"
    BLUE_FP=$(OWNER=gbrain fp qo gbrain); echo "BLUE_FP $BLUE_FP"; echo "$BLUE_FP" >"$E/BLUE_FP"
    echo "v048 search rows $(APP=$APP048 AS=gbrain app gbrain src/cli.ts search 'incident review prism' --limit 5 --json 2>/dev/null | nrows)" ;;
W1) step "W1 window opens: cap the cluster to the live container limits (2 CPUs, 14 GiB)"
    bash "$V3/01-cap.sh" ;;
W2) step "W2 importers stopped: no gbrainjob job lock held (live: also flock + ARMED absent + cron stopped)"
    OWNER=gbrain qo postgres -c "select 'job_locks_held', count(*) from pg_locks where locktype='advisory' and classid=7271 and objid in (621753650,480409263,854836907) and granted" ;;
W3) step "W3 fence blue: window role created + granted, fence on, role swap in"; t0
    OWNER=gbrain qo postgres -c "create role gbrain_maint superuser login" -c "select 'maint_created', rolsuper from pg_roles where rolname='gbrain_maint'"
    OWNER=gbrain qo gbrain -f /dev/stdin <"$V3/50-fence.sql" >/dev/null
    qm postgres -v verb=create -f /dev/stdin <"$V3/53-window-role.sql"
    OWNER=gbrain qo gbrain -v DBNAME=gbrain -f /dev/stdin <"$V3/54-window-grants.sql" ;;
W3b) step "W3b fence on blue, role swap in"; t0
    OWNER=gbrain qo gbrain -c "select 'blue_fence_on', t85_fence_on('$CARD')" -c "select 'blue_fence_status', * from t85_fence_status()"
    qm postgres -v verb=swap_in -f /dev/stdin <"$V3/53-window-role.sql"
    t1 W3_fence_blue ;;
W3c) step "W3c probes on fenced blue: both layers, the four holes, the real v0.48 build as the application"
    bash "$V3/51-fence-probe.sh" gbrain
    bash "$V3/51b-fence-holes.sh"
    bash "$V3/59-build-probes.sh" gbrain 048 refused ;;
W4) step "W4 authoritative snapshot of fenced blue (pg_dump -Fc -Z1 as gbrain_owner)"; t0
    DK exec "$PG" sh -c "pg_dump -Fc -Z1 -U gbrain_owner -d gbrain -f /var/lib/postgresql/data/blue-fenced.dump"
    DK exec "$PG" sh -c "ls -l /var/lib/postgresql/data/blue-fenced.dump" | awk '{print "snapshot_bytes", $5}'
    qo gbrain -c "select 'snapshot_lsn', pg_current_wal_lsn()"
    t1 W4_snapshot ;;
W5) step "W5 restore the snapshot as green (gbrain_v060) as gbrain_owner, -O -x"; t0
    qo postgres -c "drop database if exists gbrain_v060" -c "create database gbrain_v060"
    DK exec "$PG" pg_restore -j4 -O -x -U gbrain_owner -d gbrain_v060 /var/lib/postgresql/data/blue-fenced.dump >"$E/restore-green.log" 2>&1 || echo "pg_restore rc=$?"
    echo "restore_errors $(grep -c '^pg_restore: error' "$E/restore-green.log" || true)"; { grep '^pg_restore: error' "$E/restore-green.log" || true; } | cut -c1-160 | head -5
    t1 W5_restore_green ;;
W5r) step "W5r green restore readbacks"
    qo gbrain_v060 -c "select 'green_restored', (select value from config where key='version'), (select count(*) from pages), (select count(embedding) from content_chunks), pg_get_userbyid((select datdba from pg_database where datname=current_database()))"
    qo gbrain_v060 -c "select 'green_owners', pg_get_userbyid(relowner), count(*) from pg_class where relnamespace='public'::regnamespace group by 2"
    echo "green_fp_equals_blue $( [ "$(fp qo gbrain_v060)" = "$(cat "$E/BLUE_FP")" ] && echo yes || echo NO )" ;;
W6) step "W6 build green: v0.60's own rebuild (30-green.sh)"
    bash "$V3/30-green.sh" gbrain_v060 ;;
W7) step "W7 the embed path with REAL calls, <= 200 chunks (58-embed-sample-real.sh)"
    bash "$V3/58-embed-sample-real.sh" gbrain_v060 ;;
W8) step "W8 the full re-embed, v0.60's own path, mock endpoint (56-embed-full.sh)"
    bash "$V3/56-embed-full.sh" gbrain_v060 ;;
W9) step "W9 HNSW + analyze + readbacks (31-green-index.sh)"
    bash "$V3/31-green-index.sh" gbrain_v060 ;;
W10) step "W10 schema: drop fork artifacts, compare with a fresh v0.60 init (incl. owners and ACLs)"; t0
    bash "$V3/72-schema.sh" gbrain_v060 | { grep -E '^(object_keys|summary|only_|changed_real|equal_|acl|owner)' || true; }
    t1 W10_schema ;;
W11) step "W11 green ready for the window role: grants, fence on"
    qo gbrain_v060 -v DBNAME=gbrain_v060 -f /dev/stdin <"$V3/54-window-grants.sql"
    qo gbrain_v060 -c "select 'green_fence_on', t85_fence_on('$CARD')" -c "select 'green_fence_status', * from t85_fence_status()" ;;
W12) step "W12 pre-cutover acceptance on green, as the application role (read only)"
    bash "$V3/59-build-probes.sh" gbrain_v060 060 refused ;;
C1) step "C1 stop blue's clients (live: gbrainctl compose --allow-prod stop server); no client session left"
    qo postgres -c "select 'client_sessions_on_dbs', count(*) from pg_stat_activity where datname in ('gbrain','gbrain_v060') and backend_type='client backend' and pid<>pg_backend_pid()" ;;
C2) step "C2 cutover: rename (one transaction), record the rename LSN"; t0
    bash "$V3/80-rename.sh" gbrain_v060 gbrain_v048 | tee "$E/rename-forward.out"
    t1 C2_rename ;;
C3) step "C3 acceptance on live green, still fenced and role-swapped"
    bash "$V3/59-build-probes.sh" gbrain 060 refused
    bash "$V3/51-fence-probe.sh" gbrain ;;
R1) step "R1 rollback drill (before the lift): rename back, v0.48 serves blue unchanged; then cutover again"; t0
    bash "$V3/80-rename.sh" gbrain_v048 gbrain_v060
    echo "blue_fp_unchanged $( [ "$(fp qo gbrain)" = "$(cat "$E/BLUE_FP")" ] && echo yes || echo NO )"
    bash "$V3/59-build-probes.sh" gbrain 048 refused
    t1 R1_rollback
    bash "$V3/80-rename.sh" gbrain_v060 gbrain_v048 ;;
L1) step "L1 THE LIFT (point of no return): role swap out, fence off on green, window role's grants dropped"; t0
    qm postgres -v verb=swap_out -f /dev/stdin <"$V3/53-window-role.sql"
    OWNER=gbrain qo gbrain -c "select 'green_fence_off', t85_fence_off()" -c "drop owned by gbrain_window" -c "select 'green_fence_status', * from t85_fence_status()"
    t1 L1_lift
    OWNER=gbrain bash "$V3/59-build-probes.sh" gbrain 060 ok ;;
L1b) step "L1b remove the post-lift probe page with v0.60's own delete (as an agent would)"
    rc=0; AS=gbrain app gbrain src/cli.ts delete --force t85-probe/v060-put >/dev/null 2>&1 || rc=$?
    echo "v060 cli delete rc=$rc"
    OWNER=gbrain qo gbrain -c "select 'probe_pages_live', count(*) from pages where slug like 't85-probe/%' and deleted_at is null" ;;
L2) step "L2 close: fence functions dropped on green, gbrain_maint dropped, final schema compare"
    OWNER=gbrain qo gbrain -f /dev/stdin <"$V3/74-fence-drop.sql"
    OWNER=gbrain qo postgres -c "drop role gbrain_maint" -c "select 'roles', string_agg(rolname||':oid10='||(oid=10)||',super='||rolsuper||',login='||rolcanlogin, ' ' order by rolname) from pg_roles where rolname like 'gbrain%'"
    DK exec "$PG" pg_dump -s -O -x -U gbrain -d gbrain >"$D/logs/schema/final.schema.sql"
    python3 "$V3/71-schema-compare.py" "$D/logs/schema/fresh.schema.sql" "$D/logs/schema/final.schema.sql" | { grep -E '^(object_keys|summary|only_|changed_real|equal_)' || true; }
    APP=$APP AS=gbrain app gbrain src/cli.ts embed --stale --dry-run --json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print("final_stale", {k:d.get(k) for k in ("would_embed","would_restamp","failures")})' ;;
*) echo "unknown step $s"; exit 2 ;;
esac; done
