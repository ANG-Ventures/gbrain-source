gbrain v0.60 upgrade, OPERATOR CHECKLIST (RUNBOOK v3.2, t_d6ce2b68). One line per step: do -> readback. Tick both.
V32=~/gbrain-upgrade-v32 (t85/v3.2), W=$V32/window (W/state.env = the one receipt the scripts read). Full text: RUNBOOK.md.
Window booked 6.5 h. Not taken (operator ruling): prod-shaped Compose/promotion rehearsal, WAL-slot study, moving 19.

PRE  0a hermes-agent #660/#661 live, gateways restarted         -> merge-base 1ad23e16 in runtime; gateway starts > 12-02 16:34 [ ]
     0b both score printers use fused_score; preflight.sh check0b -> fused_score_lines >= 1 each; STEP0B=ok. rc 2 = BLOCKED  [ ]
     0c M, P; Studio: fetch P, build from NEXT; nas: P via bundle into ~/gbrain-standby-next, branch t85-pin=P, build there
                                                                 -> M label on all images both hosts; STACK + nas canonical
                                                                    at today; OLD amd64 images still on nas               [ ]
     0d disk / shm                                               -> >= 90 GB free; ShmSize 8407482368                      [ ]
     0e CAP=100 is embed-launch.sh's default; nobody types a cap  -> (nothing to run)                                      [ ]
     0f cp -r t85/v3.2 $V32; mkdir+chmod 777 $W/gh060 (G060 home) -> ls $V32/cutover.sh $W/gh060                         [ ]
     0g preflight.sh record <M> <P>                              -> OLD_SHA OLD_REV M P NAS_OLD_SHA BLUE_OID ARMED_PRE
                                                                    VCRON_x2 QUEUE_SINCE in W/state.env                   [ ]
     0h ruled: default source opted OUT of shared skills on green at 6c (undo: shared-skills-off.sh on) -> nothing to run  [ ]
WIN  1  preflight.sh freeze; hermes cron pause 70c54de14efe dd1e1edb0001
                                                                 -> FREEZE=held Studio AND nas; swap status open=- both;
                                                                    preflight.sh state: both crons paused                  [ ]
     2  rm /state/ARMED; wait; stop cron (--allow-prod)          -> job locks 0; receipts ended; cron Exited; only pool    [ ]
     3  50-fence.sql; fence_on                                   -> 48|0|22|t; probes FENCED; allowlist open               [ ]
     4  pg_dump -Fc -Z1; preflight.sh bluefp                     -> > 13 GB; BLUE_FP in receipt                            [ ]
     5  createdb gbrain_v060; pg_restore -O -x; preflight.sh green -> 0 errors; 147|blue count|gbrain; fp = BLUE_FP; GREEN_OID
        NOTHING ELSE LARGE ON gbrain-pg UNTIL 8 ENDS (docker stats between steps)                                        [ ]
     6a fence_off green  6b 147->145  6c apply-migrations | tee 6c.log; schema-replay-check.sh 6c.log <rc>
        -> 0|48|22|f; 145; STOP with ONLY the [shared-skills] action_required line; then shared-skills-off.sh off
        -> DBASSERT=ok, SHARED_SKILLS=off configured=false; apply-migrations | tee 6c-2.log; check 6c-2.log -> 6c=ok; 344  [ ]
     6d drop HNSW 6e drain 6f census 6g stale dry-run              -> index 0; 0 failed 0 remaining; vectors 0; would_embed  [ ]
     7  embed-launch.sh start; docker logs -f gbrain-t155-embed; embed-launch.sh wait (resume = start again)
                                                                 -> PREFLIGHT=ok (gbrain_v060 + GREEN_OID + 344 +
                                                                    api.openai.com); SETTLED; LEDGER charged <= 100;
                                                                    dry-run would_embed 0. cost_cap / exhausted = STOP      [ ]
     8  statement_timeout 0 + lock_timeout 0 (shown), HNSW 7GB/2 workers; vacuum analyze -> indisvalid t; 0 invalid        [ ]
     9  73 cleanup + 2 functions + fresh compare                 -> changed_real 0; acl only_fresh 0 only_green 0           [ ]
     10 fence_on green                                           -> 170|0|27|t; app reads; insert FENCED                    [ ]
CUT  11 cutover.sh --through 11                                  -> server stopped; 0 sessions                              [ ]
     12 cutover.sh --through 12                                  -> RENAME_LSN; green OID = gbrain open, blue = gbrain_v048
                                                                    closed; 344; STACK at P                                 [ ]
     13 cutover.sh --through 13                                  -> up: M, green OID, 344; pg StartedAt same; STATUS=ok;
                                                                    ARMED absent                                            [ ]
     14 acceptance (rail, prefetch, grounding, digest dry, probes) + G060 DB=gbrain: apply-migrations --list -> applied
        0.53.0; doctor --json -> host_work_checks [] (by code); then cutover.sh --accepted. FAIL -> rollback.sh        [ ]
     15 cutover.sh --through 15                                  -> nas canonical at P; REPIN=ok; replayed past RENAME_LSN;
                                                                    same db OIDs both; nas images M; FRESH ELIGIBLE=yes;
                                                                    slot active reserved                                    [ ]
==== POINT OF NO RETURN: before 16 rollback = rollback.sh (re-runnable, any point 11..15). After 16: fix forward only. ====
LIFT 16 echo LIFT=... >> W/state.env FIRST; then fence_off on gbrain -> 170; 0|170|27|f; health ok                          [ ]
     17 post-cutover check                                        -> would_embed 0; put+delete rc 0; STATUS=ok               [ ]
     18 nightly-first.sh; 74 drop; resume crons to VCRON_*; nas standby status --host nas-fleet; preflight.sh release
                                                                 -> receipt result=ok fresh; RECONCILE=ok (missing 0 every
                                                                    root); ARMED; fence objects 0; FRESH ELIGIBLE=yes;
                                                                    FREEZE=released both                                    [ ]
AFTER 19 origin-twins preview, then apply                         -> 29 groups / 58 pages; pages_live_origin_key 1           [ ]
     20 day 7: drop gbrain_v048, rm snapshot                      -> pg_database without gbrain_v048                         [ ]
R1 (before 16 only): rollback.sh (re-run after any interruption)  -> blue OID = gbrain open 147, fp = BLUE_FP, fence 0;
   green = gbrain_v060 closed; STACK at OLD; OLD running; ARMED + crons = pre-window; nas at NAS_OLD, images OLD,
   replayed past ROLLBACK_LSN; FREEZE released. Then v0.48 search rows; v0.48 put + delete rc 0                           [ ]
