t_bb653184 gbrain v0.48.2 -> v0.60.785 upgrade, RUNBOOK v3.1 (daedalus-opus). v3 with the role rename cut out; the trigger
fence is the only write fence. Re-rehearsed on ace-media scratch (/srv/ci/scratch/t_bb653184): an isolated pg16 cluster
(the live compose image pgvector@sha256:1d533553, --network none) with the live postgres settings, capped to the live
container limits (2 CPUs, 14 GiB, shm 8 GiB) from W1 on. Source: the 08:31 pre-upgrade dump
(/srv/ci/scratch/t_85e7b5f0/dump/gbrain-live.dump, not re-dumped, untouched). Builds: gbrain-source 1e104270 (PR #20
head, v0.60.785) and 7969d968 (today's pin, v0.48.2). No live write. Metered embedding calls: 0 (no key anywhere; the
embed steps were not re-run). Runbook: t85/v3.1/RUNBOOK.md; one page: CHECKLIST.md; scripts t85/v3.1/*; evidence
(aggregates and statement shapes only, no row text) t85/v3.1/evidence/.

0. WHAT CHANGED AGAINST v3
   Deleted: 53-window-role.sql, 54-window-grants.sql; the roles gbrain_maint and gbrain_window; PGM(); swap_in / swap_out;
     `drop owned by gbrain_window`; the day-7 DROP ROLE; every readback that read them (window_role_privs, the
     gbrain_owner/oid10 role lines, "the server reconnected as the window role"). PGU is gone: PG() is always -U gbrain,
     G060 connects as gbrain.
   Changed steps: 3 (fence blue = 50-fence.sql + t85_fence_on, nothing else), 4 and 5 (pg_dump / pg_restore as gbrain;
     green's datdba gbrain), 10 (fence green only, no grants), 14 (still fenced; no role swap), 16 (the lift is one call:
     t85_fence_off; no reconnect), 18 (74-fence-drop only; roles unchanged), 20 (drop the database, no role), R1 (no
     swap_out / drop owned / gbrain_maint). New: a runbook section "The fence and its two limits".
   Unchanged (v3 stands, not re-run): no vector carry; step 6's rebuild; step 7's full re-embed with --max-usd 100 and the
     stop/resume note with the 3-minute rule; step 8 HNSW; step 9 schema; step 15 standby readback; the fence lift as the
     point of no return; R1 before it; no swap in the window. The cut does not touch the embed, the index, the schema or
     the standby, so W7-W10 and the standby drill were not repeated (evidence: t85/v3/evidence).
   Scripts: 50-fence.sql (header only: one layer, the two limits; SQL unchanged, allowlist unchanged with the four v0.60
     tables); lib.sh (one role: qm/MAINT gone, qo = gbrain); 51-fence-probe.sh (one role; adds ON CONFLICT, MERGE, CREATE
     INDEX, DROP TRIGGER, the allowlist DELETE, and the two limits as probes); 51b (gbrain only); 59-build-probes.sh (HTTP
     server and MCP over HTTP for both builds); 30-green.sh (as gbrain; readback of idx_chunks_embedding after 6c); 50b
     (no grants); 80-rename.sh (comment). New: 32-green-restore.sh (step 5, with the item-4 exclusion switch),
     61-serve-soak.py (item b), 62-mcp-http.ts (MCP-over-HTTP client), 63-mint-token.sh (rehearsal bearer token),
     64-fence-refusals.py (refusal census from the postgres log), 90-e2e.sh (v3.1 order), 91-seg.sh / 92-r1-delete-redo.sh
     (re-run segments, below). 55-58, 72 mechanically renamed gbrain_owner -> gbrain (not re-run).

1. (a) FENCE ON BLUE WITH THE APPLICATION AS OWNER (evidence/e2e-seg1.out, e2e-seg2b.out)
   Blue = the dump restored as `gbrain` (1,357 s uncapped; 0 errors; v147, 50,960 pages, 1,029,117 chunks/vectors;
   BLUE_FP 50960 bedb58c8..., the same as v3's). Roles before and after the fence: gbrain:oid10=true,super=true (only).
   Step 3: 50-fence.sql + t85_fence_on -> 48 targets, status 48|0|22|t, 0 s.
   51-fence-probe.sh as gbrain (OID 10, superuser, owner):
     read pages OK 50,960
     REFUSED by the fence: INSERT, UPDATE, DELETE (zero rows), TRUNCATE, COPY, INSERT ON CONFLICT DO NOTHING, MERGE,
       CREATE TABLE, CREATE SCHEMA, CREATE INDEX, ALTER TABLE .. DISABLE TRIGGER, DROP TRIGGER (the fence's own)
     OK (allowlist): INSERT into mcp_request_log, DELETE from it
     limits, OK by design: nextval (put back with setval, sequence_restored yes); with SET LOCAL
       session_replication_role=replica the INSERT got past the fence and failed only on a NOT NULL check (rolled back)
     content_unchanged yes, probe_rows_left 0
   51b on a scratch database with the shapes live lacks, as gbrain: INSERT via a partitioned parent, directly into the
     child partition, into a second-schema table, CREATE TABLE after the fence: all REFUSED by the fence; nextval OK
     (limit 2); rows_landed 0, tables_after 0.
   The v0.48 build as gbrain on fenced blue (59): CLI search 5 rows; CLI put rc=1 "gbrain maintenance fence: INSERT on
     public.pages refused"; MCP stdio search 5 rows; `serve --http` /health 200 (0.48.2.0), running; MCP over HTTP with
     a token minted under the fence (v0.48 `auth create` rc 0: access_tokens is on the allowlist) search 5 rows.
   The v0.48 servers under the fence for longer (91-seg.sh soak048: stdio `serve` + `serve --http`, 120 s idle, 10
     searches each over MCP stdio and MCP over HTTP): 20/20 searches 5 rows, /health 200 at start and end, both still
     running. The fence refused 21 statements, 2 shapes (64-fence-refusals.py over the interval):
       x20 UPDATE pages SET last_retrieved_at = NOW() WHERE id = ANY(..) AND (.. older than 5 min)  - one per search, the
           retrieval-recency write-back, logged "write-back failed (best-effort)" and ignored. Matters: no. The live
           v0.48 server will log one per search from step 3 to step 11; the window's searches do not bump
           last_retrieved_at. v3's window role refused the same statement (permission denied).
       x1  UPDATE pages p SET links_extracted_at = .. FROM unnest(..)  - once at server start. Matters: no (a bookkeeping
           marker; the live server is already running at step 3, so it is not expected in the window at all).

2. THE TWO LIMITS (RUNBOOK "The fence and its two limits"; the operator accepted both)
   session_replication_role=replica bypasses the fence (superuser only; gbrain is one). How "no fleet client sets it" was
   checked, 2026-12-02 22:00 PT, read-only:
     v0.48.2 source (the live build): 0 occurrences (rg src).
     v0.60 source: only src/shadow/replay-copy.ts (`gbrain shadow replay`) and src/core/persistence/graduation-copy.ts
       (engine graduation, `gbrain migrate` between engines): operator commands; not on any serve, search, sync, import,
       embed or projection path.
     Studio (ssh studio, rg): ~/gbrain, ~/.hermes/scripts, ~/gbrain-stack-live, ~/.hermes/runtime/hermes-agent: 0
       files.
     Live gbrain-pg pg_stat_statements: 1,349 statements / 1,169,846 calls since the 2026-11-26 20:16 UTC start
       (stats_reset = postmaster start, dealloc 0: nothing evicted; track_utility on, track top): 0 statements naming
       session_replication_role, 0 naming DISABLE TRIGGER. The SET statements recorded (33) are statement_timeout,
       lock_timeout, hnsw.ef_search, default_transaction_read_only, pg_dump's session settings; the parameterised
       set_config($2,$1,$3) (6,121 calls) is v0.48's set_config('hnsw.ef_search'|'app.scopes', ..) (postgres-engine.ts).
     pg_subscription 0 (no logical apply worker, which would run as replica); the standby is physical.
     pg_db_role_setting: no role or database default for it.
   nextval: allowed for every role; allocator state only (blue's sequences are copied nowhere after the snapshot; a
     rollback to blue keeps ids unique: a gap, never a reuse). Probed: allowed, put back.

3. (b) GREEN BUILT AND FENCED; v0.60 SERVE AND SERVE --HTTP AS THE OWNER (evidence/e2e-seg3.out, e2e-seg4.out W11-W12s)
   Green built by step 5 as written + 30-green.sh (as gbrain): restore 909 s, 0 errors, 147 / 50,960 / owner gbrain,
   fp = BLUE_FP; 6c 324 s -> 344, "29 duplicate-origin group(s)"; 6e drain 850 s, 50,960 rebuilt 0 failed 0 remaining;
   6f 1,040,319 chunks, 0 vectors, queue 0; 6g would_embed 1,034,601 failures 0 (= v3). Build total 1,178 s.
   Step 10: t85_fence_on -> 174, status 174|0|27|t, 3 s. (174, not v3's 170: step 9's cleanup was not re-run, so the three
   July backup tables and embedding_runs are still there; on live, after step 9, expect 170|0|27|t.)
   As gbrain on fenced green (W12): CLI search 5; CLI put rc=1, probe pages 0; MCP stdio search 5; `serve --http` /health
   200 (0.60.785.0), running; v0.60 `auth create` under the fence rc 0 (allowlist); MCP over HTTP search 5. 51-fence-probe
   on green: the same table as blue (every write REFUSED, allowlist OK, limits as designed, content_unchanged yes).
   Soak (61-serve-soak.py, 606 s): stdio `serve` and `serve --http` started as gbrain, 600 s idle (liveness read every
   60 s: both running every time), then 10 searches over MCP stdio and 10 over MCP over HTTP: 20/20 isError none, 5 rows
   each (stdio 83-277 ms, HTTP 89-258 ms); /health 200 at start and end; at the end the HTTP container running, exit 0,
   and the stdio server running (it exited cleanly on stdin end when the probe closed it). Neither server exited.
   Every statement the fence refused in the 606 s (171, 5 shapes; from the postgres log):
     x122 INSERT persistence_consumers (WITH purged AS (DELETE .. stale) INSERT ..)  - the persistence consumer's
          registration heartbeat, ~every 10 s per server; the server logs it once ("consumer_heartbeat
          reason=renewal_failed") and keeps serving. Matters: no. It is v0.60's write-queue consumer; content writes are
          refused in the window anyway, and it registers on the first heartbeat after the lift (L1: put + delete rc 0).
          Cost: ~6 postgres ERROR lines a minute per server in the log.
     x20  INSERT page_write_guards .. ON CONFLICT DO NOTHING (with 3 follow-on "transaction is aborted" reads: guard
          select, pages FOR UPDATE, config)  - 20 statements within one second ~5 s after the servers started, none
          after. page_write_guards is the lock taken before a page write, so this is a content write being refused:
          exactly what the window stops. Its caller was not isolated (no persistence request was queued: green holds
          only the 2 committed by L1's put and delete, made after the soak). Matters: no for serving (searches and
          health unaffected); it is the refusal the fence exists for.
     x20  INSERT page_retrievals (page_id, last_retrieved_at) .. ON CONFLICT DO UPDATE  - one per search, v0.60's
          retrieval-recency write-back ("[last-retrieved] write-back failed (best-effort)"). Matters: no (as v0.48's).
     x7   INSERT config (key, value) ON CONFLICT DO UPDATE  - the persistence executor's periodic config write,
          ~every 5 min per server + at start ("phase=execution reason=55P03"). Matters: no.
     x2   UPDATE persistence_requests (WITH expired AS ..)  - the expired-claims sweep at start, nothing to expire.
          Matters: no.
   One more ERROR in the window is the 51-fence-probe limit-1 insert (NOT NULL), from the step before the soak.
   v3 saw the same class as the window role (permission denied instead of the fence): its RESULT section 3 "logs refused
   persistence-consumer heartbeats ... non-blocking". With the owner the server needs no grant to start: v3's W12 finding
   (persistence_local_writers) stays covered by the allowlist, and no write it needs was refused.

4. (c) RENAME, ACCEPTANCE, R1, FORWARD AGAIN, LIFT, PUT, DELETE (evidence/e2e-seg4.out C1-L2, e2e-seg5.out)
   C1 client sessions 0. C2 rename (80-rename.sh, one transaction): 0 s, RENAME_LSN 1A/D106BA28, gbrain = OID 5545039
     (green), gbrain_v048 = OID 16384 closed, serving 344.
   C3 acceptance on live green, still fenced, as gbrain: v0.60 CLI search 5, put rc 1, MCP stdio 5, HTTP /health 200, MCP
     over HTTP 5, probe pages 0; 51-fence-probe: every write REFUSED, allowlist OK, 174|0|27|t.
   R1 (rename back): 0 s rename + probes = 8 s; serving 147; blue_fp_unchanged yes; v0.48 CLI search 5, put REFUSED by
     the fence, MCP stdio 5, HTTP /health 200, MCP over HTTP 5. R1's close on blue: t85_fence_off + 74-fence-drop, 1 s;
     fence objects 0; v0.48 put rc 0 (blue writes again). The drill's delete used v0.60's `--force`, which v0.48 does
     not take (rc 1; a rehearsal-script slip, fixed in 90-e2e.sh); redone by 92-r1-delete-redo.sh: v0.48 `delete <slug>`
     rc 0, probe pages 0, blue re-fenced and closed again.
   Forward again: blue re-fenced (48), rename 0 s, gbrain = 5545039, serving 344.
   L1 THE LIFT: t85_fence_off -> 174, status 0|174|27|f, 0 s. No role statement, no reconnect: the server's role never
     changed. As gbrain: v0.60 CLI search 5; CLI put rc 0 (probe page 1); MCP stdio 5; HTTP /health 200; MCP over HTTP 5.
   L1b v0.60 delete rc 0, probe pages 0.
   L2 74-fence-drop: triggers 0, event trigger 0, functions 0 (0 s); roles = gbrain:oid10=true,super=true,login=true, as at
     P2; rehearsal token revoked (rc 0). final stale would_embed 1,034,601: expected here, the embed (step 7) was not
     re-run in v3.1; v3's L2 read 0 after its embed.

5. (d) ITEM 4, EXCLUDE idx_chunks_embedding FROM THE GREEN RESTORE: NOT TAKEN. Step 5 stays as in v3.
   Code: apply-migrations calls initSchema() (src/commands/apply-migrations.ts:999), which replays the embedded schema
   BEFORE running migrations (src/core/postgres-engine.ts:777); the schema carries
   `CREATE INDEX IF NOT EXISTS idx_chunks_embedding ON content_chunks USING hnsw (embedding vector_cosine_ops)`
   (src/schema.sql:411, kept for dims <= 2000 by src/core/vector-index.ts; ours are 1536). So with the index left out of
   the restore, 6c rebuilds it over the OLD vectors before 6d can drop it.
   Rehearsed (evidence/item4/): restore with `pg_restore -L` minus the one INDEX entry (816 -> 815 entries): 329 s,
   0 errors, index absent. 6c then started the HNSW build inside the schema replay (pg_stat_progress_create_index on
   content_chunks, 200k -> 420k tuples) and the pool's 5-minute statement_timeout (src/core/db.ts) cancelled the replay:
   "Schema migration failed: canceling statement due to statement timeout" after 301 s (06:23:15 -> 06:28:16 UTC); the
   command went on to the orchestrator migrations and started a second build. Stopped there; green dropped and rebuilt by
   step 5 as written (909 s restore, 6c 324 s, index present after 6c at 7,921 MB, dropped at 6d). So the exclusion
   saves 580 s of restore only to move the build into 6c, where on the live box (2 CPUs, 1 GB maintenance_work_mem) it
   exceeds the replay's timeout and fails step 6c. Leaving it.

6. (e) WALL TIMES (2 CPUs / 14 GiB cap, live settings) AND THE WINDOW
   Changed steps, v3.1 vs v3:
     step 3  fence blue                 0 s    (v3: 1 s with role create/rename/grants)
     step 4  snapshot                 205 s    (v3 205 s; unchanged step, run because the cut moved its role)
     step 5  restore green            909 s    (v3: "~15-19 min, end not captured"; this is the measured end)
     step 6  build green            1,178 s    (v3 1,213 s; unchanged step, run to build green; 6c 324, 6e 850)
     step 10 fence green                3 s    (v3: <1 s grants + fence)
     step 12 rename                     0 s    (v3 1 s)
     step 16 lift                       0 s    (v3 0 s: swap out + fence off + drop owned)
     step 18 fence drop                 0 s    (v3: + drop role gbrain_maint)
     R1      rename back + probes 8 s; unfence blue 1 s
   Window total, v3's table with the measured step 5 and the role steps gone:
     step 3 fence                                 0 s
     step 4 snapshot                            205 s
     step 5 restore                             909 s   (v3 1,140 s upper bound)
     step 6 build                             2,656 s   (kept: the outside read's slower run; this rehearsal 1,178 s)
     step 7 embed                             6,350 s   (live estimate, t85/v3/RESULT.md; range 1.1-3.5 h)
     step 8 HNSW + analyze                      776 s   (v3)
     steps 9-10 schema, fence                   ~60 s
     steps 11-15 cutover, acceptance, standby  ~900 s   (operator time; rename 0 s, `up` ~10-20 s)
     TOTAL                                   11,856 s = 3 h 18 min  (v3 12,088 s = 3 h 22 min; 2 h 37 min with the embed
                                                                    at the TPM floor, 5 h 4 min at 2x the fitted latency)
   Book 5.5 h, as v3. Content writes are refused from step 3 to step 16; reads are served by blue until step 11 and by
   green from step 13.

Re-rehearsal log (in order; evidence/): r0-restore.out (blue, 1,357 s uncapped); e2e-seg1.out (P2 W1 W2 W3 W3t W3c);
   item4/ (W4 snapshot 205 s, W5 with the exclusion 329 s, W6 cancelled in 6c); e2e-seg2b.out (v0.48 soak + its refusal
   census); e2e-seg3.out (W5b step 5 as written 909 s, W6 1,178 s); e2e-seg4.out (W11 W11t W12 W12s C1 C2 C3 R1 L1 L1b
   L2); e2e-seg5.out (R1 delete redo). Interruptions: the item-4 run stopped by hand in 6c (by design of the check); the
   soak's in-script postgres-log read for v0.48 used a time without a zone (docker read it as local, 0 lines; fixed in
   61, re-read with 64 over the same interval); R1's delete flag (above).

deviations: none on live. Live reads only, read-only: pg_stat_statements / pg_stat_statements_info / pg_settings /
pg_subscription / pg_db_role_setting on gbrain-pg, and rg over four Studio trees (section 2). Rehearsal containers and
databases on ace-media scratch only; removed at the end (99-cleanup.sh readback in the handback). The source dump is
untouched.

follow-ups:
- gbrain v0.60 `put` under the fence (W12, C3): one CLI put made 330 refused INSERTs into persistence_counters in ~9 s
  before exiting rc 1 (64-fence-refusals over 07:09:41-07:09:50Z). Harmless in the window (nothing lands), but it is a
  tight retry on a non-retryable error (55P03); worth an upstream look.
- t85/v3.1/RUNBOOK step 10 readback: 170|0|27|t assumes step 9 ran (174 without it); the operator reads after step 9.
- The v0.60 startup page_write_guards attempts (section 3, x20 in one second) have no isolated caller; harmless under the
  fence, but worth naming before the window if the owner wants every refusal explained.
- deploy/stack/tests/*.py still run in no CI workflow (from v2).
