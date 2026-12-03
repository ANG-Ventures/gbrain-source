#!/bin/bash
# t85/v3.1/90-e2e.sh: the v3.1 re-rehearsal (card t_bb653184): RUNBOOK v3.1 on a fresh restore of the pre-upgrade dump,
# in runbook order, re-running only what the v3 -> v3.1 cut touches. The application is `gbrain` (OID 10, the owner)
# throughout: no maintenance role, no window role, no role swap. The fence is 50-fence.sql only.
# Not re-run (untouched by the cut; v3 evidence stands, t85/v3/evidence/e2e): P1 fresh init, W7 real-call sample,
# W8 full mock embed + stop/resume drills, W9 HNSW + analyze, W10 schema compare.
# Run in segments with STEPS="P2 W1 ..." (default: all, in order).
. "$(dirname "$0")/lib.sh"
V3=$(dirname "$0"); E=$D/e2e; mkdir -p "$E"
step() { printf '\n%s ===== %s\n' "$(date -Is)" "$*"; }
fp() { "$@" -c "select count(*)||' '||md5(string_agg(source_id||'/'||slug||':'||coalesce(content_hash,''), ',' order by source_id, slug)) from pages where deleted_at is null"; }
roles() { qo postgres -c "select 'roles', string_agg(rolname||':oid10='||(oid=10)||',super='||rolsuper||',login='||rolcanlogin, ' ' order by rolname) from pg_roles where rolname like 'gbrain%'"; }
ALL="P2 W1 W2 W3 W3t W3c W4 W5 W6 W11 W11t W12 W12s C1 C2 C3 R1 L1 L1b L2"
for s in ${STEPS:-$ALL}; do case $s in
P2) step "P2 pre-window baseline on blue (v0.48)"
    echo "blue_version $(qo gbrain -c "select value from config where key='version'")"
    BLUE_FP=$(fp qo gbrain); echo "BLUE_FP $BLUE_FP"; echo "$BLUE_FP" >"$E/BLUE_FP"
    roles
    echo "v048 search rows $(APP=$APP048 AS=gbrain app gbrain src/cli.ts search 'incident review prism' --limit 5 --json 2>/dev/null | nrows)" ;;
W1) step "W1 window opens: cap the cluster to the live container limits (2 CPUs, 14 GiB)"
    bash "$V3/01-cap.sh" ;;
W2) step "W2 importers stopped: no gbrainjob job lock held (live: also ARMED absent + cron stopped)"
    qo postgres -c "select 'job_locks_held', count(*) from pg_locks where locktype='advisory' and classid=7271 and objid in (621753650,480409263,854836907) and granted" ;;
W3) step "W3 fence blue (RUNBOOK v3.1 step 3): 50-fence.sql, fence on. No role is created, renamed or granted."; t0
    qo gbrain -f /dev/stdin <"$V3/50-fence.sql" >/dev/null
    qo gbrain -c "select 'blue_fence_on', t85_fence_on('$CARD')" -c "select 'blue_fence_status', * from t85_fence_status()"
    t1 W3_fence_blue
    roles ;;
W3t) step "W3t mint a rehearsal token on FENCED blue with v0.48's auth create (access_tokens is allowlisted)"
    bash "$V3/63-mint-token.sh" gbrain 048 ;;
W3c) step "W3c probes on fenced blue as the application (= owner): writes refused, allowlist open, the four holes, v0.48 build"
    bash "$V3/51-fence-probe.sh" gbrain
    bash "$V3/51b-fence-holes.sh"
    bash "$V3/59-build-probes.sh" gbrain 048 refused ;;
W4) step "W4 authoritative snapshot of fenced blue (pg_dump -Fc -Z1 as gbrain)"; t0
    DK exec "$PG" sh -c "pg_dump -Fc -Z1 -U gbrain -d gbrain -f /var/lib/postgresql/data/blue-fenced.dump"
    DK exec "$PG" sh -c "ls -l /var/lib/postgresql/data/blue-fenced.dump" | awk '{print "snapshot_bytes", $5}'
    qo gbrain -c "select 'snapshot_lsn', pg_current_wal_lsn()"
    t1 W4_snapshot ;;
W5) step "W5 restore the snapshot as green (gbrain_v060) as gbrain, -O -x; EXCLUDE_HNSW=${EXCLUDE_HNSW:-1} (item 4)"
    EXCLUDE_HNSW=${EXCLUDE_HNSW:-1} bash "$V3/32-green-restore.sh" gbrain_v060
    echo "green_fp_equals_blue $( [ "$(fp qo gbrain_v060)" = "$(cat "$E/BLUE_FP")" ] && echo yes || echo NO )" ;;
W6) step "W6 build green: v0.60's own rebuild (30-green.sh), as gbrain"
    bash "$V3/30-green.sh" gbrain_v060 ;;
W11) step "W11 fence green (RUNBOOK v3.1 step 10): fence on, no grants"; t0
    qo gbrain_v060 -c "select 'green_fence_on', t85_fence_on('$CARD')" -c "select 'green_fence_status', * from t85_fence_status()"
    t1 W11_fence_green ;;
W11t) step "W11t mint a rehearsal token on FENCED green with v0.60's auth create (access_tokens is allowlisted)"
    bash "$V3/63-mint-token.sh" gbrain_v060 060 ;;
W12) step "W12 pre-cutover acceptance on fenced green as the application (= owner)"
    bash "$V3/59-build-probes.sh" gbrain_v060 060 refused
    bash "$V3/51-fence-probe.sh" gbrain_v060 ;;
W12s) step "W12s v0.60 serve + serve --http as the owner under the fence: ${SOAK_IDLE:-600} s idle + 2x${SOAK_N:-10} searches"
    python3 "$V3/61-serve-soak.py" gbrain_v060 "${SOAK_IDLE:-600}" "${SOAK_N:-10}" ;;
C1) step "C1 stop blue's clients (live: gbrainctl compose --allow-prod stop server); no client session left"
    qo postgres -c "select 'client_sessions_on_dbs', count(*) from pg_stat_activity where datname in ('gbrain','gbrain_v060') and backend_type='client backend' and pid<>pg_backend_pid()" ;;
C2) step "C2 cutover: rename (one transaction), record the rename LSN"; t0
    bash "$V3/80-rename.sh" gbrain_v060 gbrain_v048 | tee "$E/rename-forward.out"
    t1 C2_rename ;;
C3) step "C3 acceptance on live green, still fenced (rollback is still R1)"
    bash "$V3/59-build-probes.sh" gbrain 060 refused
    bash "$V3/51-fence-probe.sh" gbrain ;;
R1) step "R1 rollback drill (before the lift): rename back, v0.48 serves blue unchanged; fence off + drop on blue; then forward again"; t0
    bash "$V3/80-rename.sh" gbrain_v048 gbrain_v060
    echo "blue_fp_unchanged $( [ "$(fp qo gbrain)" = "$(cat "$E/BLUE_FP")" ] && echo yes || echo NO )"
    bash "$V3/59-build-probes.sh" gbrain 048 refused
    t1 R1_rollback_rename_back
    # R1's own close on blue (RUNBOOK R1): fence off + 74; proved here, then blue is re-fenced for the forward drill
    t0; qo gbrain -c "select 'blue_fence_off', t85_fence_off()" >/dev/null; qo gbrain -f /dev/stdin <"$V3/74-fence-drop.sql"
    t1 R1_unfence_blue
    rc=0; out=$(printf -- '---\ntitle: t85 v3.1 R1 probe\n---\n\nsynthetic probe page (rehearsal only).\n' | APP=$APP048 AS=gbrain appi gbrain src/cli.ts put t85-probe/r1-unfenced 2>&1) || rc=$?
    echo "v048 put on unfenced blue rc=$rc (ok expected: blue writes again after R1)"
    rc=0; APP=$APP048 AS=gbrain app gbrain src/cli.ts delete t85-probe/r1-unfenced >/dev/null 2>&1 || rc=$?   # v0.48: no --force
    echo "v048 delete rc=$rc"; qo gbrain -c "select 'r1_probe_pages', count(*) from pages where slug like 't85-probe/%' and deleted_at is null"
    # the drill continues forward: put blue back to its fenced state (as at step 3) and cut over again
    qo gbrain -f /dev/stdin <"$V3/50-fence.sql" >/dev/null; qo gbrain -c "select 'blue_refenced', t85_fence_on('$CARD')"
    bash "$V3/80-rename.sh" gbrain_v060 gbrain_v048 ;;
L1) step "L1 THE LIFT (point of no return): fence off on green. Nothing else: no role to swap, no grants to drop"; t0
    qo gbrain -c "select now()" -c "select 'green_fence_off', t85_fence_off()" -c "select 'green_fence_status', * from t85_fence_status()"
    t1 L1_lift
    bash "$V3/59-build-probes.sh" gbrain 060 ok ;;
L1b) step "L1b remove the post-lift probe page with v0.60's own delete (as an agent would)"
    rc=0; AS=gbrain app gbrain src/cli.ts delete --force t85-probe/v060-put >/dev/null 2>&1 || rc=$?
    echo "v060 cli delete rc=$rc"
    qo gbrain -c "select 'probe_pages_live', count(*) from pages where slug like 't85-probe/%' and deleted_at is null" ;;
L2) step "L2 close: fence functions dropped on green; roles unchanged from P2; rehearsal tokens revoked"; t0
    qo gbrain -f /dev/stdin <"$V3/74-fence-drop.sql"
    t1 L2_fence_drop
    roles
    bash "$V3/63-mint-token.sh" gbrain 060 revoke
    AS=gbrain app gbrain src/cli.ts embed --stale --dry-run --json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print("final_stale", {k:d.get(k) for k in ("would_embed","would_restamp","failures")})' || echo "final_stale dry-run failed" ;;
*) echo "unknown step $s"; exit 2 ;;
esac; done
