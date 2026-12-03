gbrain v0.60 upgrade, OPERATOR CHECKLIST (RUNBOOK v3.1, t_bb653184). One line per step: do -> readback. Tick both.
The application is `gbrain` (OID 10) throughout: no role is created, renamed, granted or dropped. PG() = psql -U gbrain.
Full commands: RUNBOOK.md.

PRE  0a hermes-agent #660/#661 live, gateways restarted     -> merge-base 1ad23e16 in runtime; every gateway start > 12-02 16:34  [ ]
     0b rail_render.py:44 (operator) + grounding.sh:114 (hermes-home#15379) use fused_score -> grep fused_score: one hit each [ ]
     0c merge #20 (M), pin PR (P), build from NEXT@P + nas      -> image revision label = M on both hosts; STACK still at today      [ ]
     0d disk / shm                                            -> >= 90 GB free; ShmSize 8407482368                                   [ ]
     0e owner's waiver: --max-usd 100 (estimate $84.73)        -> CAP in the receipt                                                 [ ]
WIN  1  no swap open (Studio + nas); pause 70c54de14efe, dd1e1edb0001 -> SWAP=status open=- ; lock free ; both crons paused        [ ]
     2  rm /state/ARMED; wait; stop cron (--allow-prod)        -> job locks 621753650/480409263/854836907 = 0; receipts ended;
                                                                 cron Exited; only postgres.js (+psql) on gbrain                    [ ]
     3  50-fence.sql; fence_on                                 -> 48 ; fence 48|0|22|t ; roles unchanged (gbrain oid10 super);
                                                                 app probes: insert + create table + disable trigger FENCED,
                                                                 mcp_request_log insert/delete OK; rail search rows; health ok     [ ]
     4  pg_dump -Fc -Z1 as gbrain                              -> > 13 GB; BLUE_FP written                                          [ ]
     5  createdb gbrain_v060; pg_restore -O -x as gbrain        -> 0 errors; 147 | blue count | owner gbrain; fp = BLUE_FP           [ ]
     6a fence_off green   6b 147->145   6c apply-migrations     -> 0|48|22|f ; 145 ; version 344 + "29 duplicate-origin"            [ ]
     6d drop HNSW   6e drain   6f census   6g stale dry-run     -> index 0 ; 0 failed 0 remaining ; vectors 0, queue 0 ;
                                                                 would_embed ~1,034,601, reconcile equal                             [ ]
     7  G060K embed --stale --max-usd 100 (detached; ~1.8 h)    -> dry-run would_embed 0, failures 0; vectors = text - skip chunks;
                                                                 resumed run idle 3 min -> stop + start again                      [ ]
     8  HNSW (7GB, 2 workers); vacuum analyze                   -> indisvalid t, 0 invalid indexes; analyzed t, dead ~0             [ ]
     9  73 cleanup + 2 functions + fresh compare                -> changed_real 0; acl only_fresh 0 only_green 0                     [ ]
     10 fence_on green                                         -> fence 170|0|27|t; app reads blue's count; insert FENCED         [ ]
CUT  11 stop server (--allow-prod)                              -> server not running; 0 client sessions on both DBs                [ ]
     12 rename (one txn); checkout P in STACK                   -> RENAME_LSN + both OIDs written; version 344; STACK at P          [ ]
     13 gbrainctl up --allow-prod                               -> status revision M; health ok; gbrain-pg StartedAt unchanged;
                                                                 ARMED absent                                                       [ ]
     14 acceptance (rail, prefetch, grounding, digest dry, probes) -> rows; fused 0.5..1.3; N chunks; probes FENCED. FAIL -> R1     [ ]
     15 nas: standby repin; read replay/OIDs/images/slot        -> in recovery t; replay >= RENAME_LSN t; OIDs = step 12;
                                                                 revision M both hosts; slot active, reserved                       [ ]
==== POINT OF NO RETURN: before 16 rollback = R1 (rename back). After 16: fix forward only. ====
LIFT 16 LIFT time; fence_off on gbrain                          -> 170 ; 0|170|27|f ; health ok                                           [ ]
     17 post-cutover check: stale dry-run; put+delete probe; status -> would_embed 0; rc 0 both, probe gone; STATUS=ok            [ ]
     18 ARMED; nightly-sync now; 74 drop; resume crons          -> result=ok + ingest_log row + a window file is a page;
                                                                 fence objects 0; roles unchanged; standby FRESH ELIGIBLE=yes      [ ]
AFTER 19 origin-twins preview, then apply                       -> 29 groups / 58 pages; pages_live_origin_key 1                     [ ]
     20 day 7: drop gbrain_v048, rm snapshot                    -> pg_database without gbrain_v048                                  [ ]
R1 (before 16 only): stop server+cron; rename back; STACK at today; up --allow-prod; fence_off + 74 on blue; ARMED; resume crons
   -> version 147; fingerprint = BLUE_FP; v0.48 search rows; v0.48 put + delete rc 0                                              [ ]
