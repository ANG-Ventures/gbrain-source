gbrain v0.48.2 -> v0.60.785 live upgrade, RUNBOOK v3.1 (card t_bb653184). Operator steps on the Mac Studio, in order.
v3.1 = v3 (t85/v3, t_155ff341) with ONE cut, Apollo's call of 2026-12-02 under the owner's rulings (msg 1577888114133827676):
the role rename is gone, the trigger fence stays. Everything else in v3 stands: no vector carry, full re-embed with
`--max-usd 100`, R1 before the lift, the fence lift as the point of no return, no swap in the window, the standby
readback, the stop/resume note with the 3-minute rule. Each step ends in a READBACK; do not start the next step until it
matches. Steps the cut touched were re-rehearsed on ace-media (t85/v3.1/90-e2e.sh, RESULT.md); the rest keep v3's
rehearsal (t85/v3/evidence). Times in [brackets] are a rehearsal's (v3.1 where re-run, else v3). One page: CHECKLIST.md.

What the cut removed: 53-window-role.sql, 54-window-grants.sql, the roles gbrain_maint and gbrain_window, PGM(), the
swap_in / swap_out steps, `drop owned by`, the day-7 role drop. The application is `gbrain` (OID 10, the bootstrap
superuser, owner of every relation) before, during and after the window; no role is created, renamed, granted or
dropped; no server reconnects because of the fence. Why: the window's risk is an accidental write, and the trigger layer
alone refuses the owner's every write (step 3 readback, RESULT.md section 1); agents made 0 content writes in the last
30 days (v3); the role rename was new superuser machinery on production whose pool reconnect could not be rehearsed.

Names used below
  STACK = ~/gbrain-stack-live/deploy/stack (live checkout; stays at today's tooling until step 12)
  NEXT  = ~/gbrain-stack-next/deploy/stack (a second checkout of gbrain-source at P, for build and the green build only)
  V31   = ~/gbrain-upgrade-v31 (a copy of gbrain-source t85/v3.1 at this branch)
  OLD   = 7969d9685cfb (today's pin)   M = the merge commit of gbrain-source PR #20   P = the pin PR's merge commit
  CARD  = t_bb653184        NAS = nas-fleet's stack_dir (~/gbrain-standby/deploy/stack on nas-fleet)
  PG()  { docker exec -i gbrain-pg psql -X -At -v ON_ERROR_STOP=1 -U gbrain "$@"; }      (local socket: trust on live)
  G060()  # NEW build, one-off, on the stack network, as gbrain (same password file), NO embedding key
    docker run --rm -i --network gbrain_default --entrypoint sh -e GBRAIN_HOME=/tmp/gh -e DB="${DB:?}" \
      -v "$STACK/secrets/pg-password:/run/secrets/pg-password:ro" -v "$V31:/v31:ro" "gbrain-server:${M:0:12}-arm64" -c \
      'P=$(bun -e "process.stdout.write(encodeURIComponent(require(\"fs\").readFileSync(\"/run/secrets/pg-password\",\"utf8\").trim()))");
       export DATABASE_URL="postgresql://gbrain:$P@postgres:5432/$DB?sslmode=disable"; exec bun "$@"' _ "$@"
  G060K() # the same WITH the embedding key AND the rendered config (step 7 only): add
          #   -v "$STACK/secrets/openai-key:/run/secrets/openai-key:ro" -v "$STACK/secrets/config.json:/run/secrets/config.json:ro"
          # and before the exec: export OPENAI_API_KEY="$(cat /run/secrets/openai-key)"; mkdir -p /tmp/gh/.gbrain;
          #   cp /run/secrets/config.json /tmp/gh/.gbrain/config.json   (what server/entrypoint.sh does; WITHOUT it v0.60
          #   refuses: "This brain has no explicit embedding model", rehearsed in 55-embed-smoke.sh)
          # Run it detached (docker run -d --name gbrain-t155-embed, no --rm) so a closed terminal does not stop it;
          # `docker logs -f gbrain-t155-embed` to watch.

The fence and its two limits (50-fence.sql; the operator accepted both)
  The fence is triggers only: a BEFORE INSERT/UPDATE/DELETE and a BEFORE TRUNCATE statement trigger on every user
  relation of kind r or p in every user schema (partitions included), and a ddl_command_start event trigger that
  refuses every DDL (CREATE, ALTER, DROP, GRANT, DISABLE TRIGGER, DROP TRIGGER). The operational allowlist (30 names,
  public schema only: the read path's logs, caches, leases, OAuth/token tables, v0.60's persistence_local_writers) stays
  writable. A trigger fires for every role, so it refuses the owner, a superuser, exactly as it refuses anyone.
  Limit 1: `SET session_replication_role = replica` stops ordinary triggers firing in that session (superuser only,
    and gbrain is one). A session that sets it can write. No fleet client sets it. Checked 2026-12-02: the string is in
    neither the v0.48 build's source nor any path v0.60 serves, syncs or embeds with (only `shadow replay` and engine
    graduation, operator-only commands nothing in the fleet runs); not in ~/gbrain, ~/.hermes/scripts,
    ~/gbrain-stack-live or the hermes-agent runtime tree (rg, 0 files); and the live server's pg_stat_statements (since
    the 2026-11-26 20:16 UTC start, 1,349 statements / 1.17 M calls, track_utility on, 0 evicted) holds no statement
    naming it; no logical subscription exists (pg_subscription 0), the standby is physical. Rehearsed: with it set, the
    fence did not fire (the insert reached a NOT NULL check instead; rolled back).
  Limit 2: nextval is allowed (no trigger sees a sequence). Allocator state only: blue's sequences are copied nowhere
    after the snapshot, and a rollback to blue keeps ids unique (a gap, never a reuse).

PRE-WINDOW (nothing user-visible)
 0. Land, build, check.
    a. Score consumers. hermes-agent #660 (b2af217d) and #661 (1ad23e16) are merged; gateways must have restarted after
       them. READBACK: git -C ~/.hermes/runtime/hermes-agent merge-base --is-ancestor 1ad23e16 HEAD && echo in;
       every `hermes gateway run` process started after 2026-12-02 16:34 PT (ps -axo lstart,command). Read 2026-12-02
       ~20:00: both in the runtime tree, every gateway started 17:46 or later. Operator re-checks on the day.
    b. The two remaining score printers (per-call scripts, no restart), one line each:
       ~/gbrain/rail_render.py:44   use `r.get('fused_score', r.get('score', 0))` for the [..%] figure (operator's line)
       hermes-home scripts/grounding.sh:114   `score = ch.get("fused_score", ch.get("score", ""))`: DRAFT PR
         ANG-Ventures/hermes-home#15379 (falls back to `score` on v0.48 rows, so it can land before the window)
       READBACK: grep -n fused_score ~/gbrain/rail_render.py ~/.hermes/scripts/grounding.sh -> one hit each.
    c. Merge-then-pin (deploy/stack/README.md "Before the cutover" 1): merge PR #20 (--method merge) -> M. Then the pin
       PR: hosts/studio.toml revision = M, the three image tags <M12>-arm64 and their ids; hosts/nas-fleet.toml re-pinned
       in the same PR (its own header rule) with its amd64 tags; merge -> P. Check out P in NEXT (Studio) and in a
       second checkout on nas-fleet. Build from NEXT: `cd $NEXT && ./gbrainctl build --host studio`; on nas-fleet
       `./gbrainctl build --host nas-fleet` from its P checkout. STACK is NOT moved (a stray `up` must not start NEW
       against blue).
       READBACK: for each image of M on each host: docker image inspect <img> --format '{{index .Config.Labels
       "org.opencontainers.image.revision"}}' = M (full sha); STACK still at today's commit (git -C $STACK log -1).
    d. Disk and shm: green needs ~40 GB beside blue's 30 GB plus the 13.4 GB snapshot. READBACK: docker exec gbrain-pg
       df -h /var/lib/postgresql/data (3.7 T free on 2026-12-02); docker inspect gbrain-pg ShmSize 8407482368.
    e. The approval number for step 7: the owner's one-time waiver of the $8/day embedding cap is spent as
       `--max-usd CAP` with CAP = 100 (t85/v3/RESULT.md "Live embed estimate": $84.73 + 18%). Write CAP in the receipt.
    f. cp -r <this branch>/t85/v3.1 $V31.

THE WINDOW
 1. No swap in the window, and none open. The swap tool is the only way the standby becomes primary (gbrain-standby-watch
    only pages). State this to anyone who may run `gbrainctl swap` and do not run it until step 18.
    READBACK, on the Studio AND on nas-fleet: `cd $STACK && ./gbrainctl swap status` ends `SWAP=status open=-`; the swap
    lock is free: python3 -c 'import fcntl;fcntl.flock(open("'$HOME'/.local/state/gbrain-swap/.lock"),
    fcntl.LOCK_SH|fcntl.LOCK_NB);print("free")' -> free (no such file on nas-fleet = no swap ever ran there: fine).
    Read on the Studio 2026-12-02: two swaps, both state=ok, `SWAP=status open=-`, lock free.
    Pause the hermes crons gbrain-stack-watch 70c54de14efe and gbrain-standby-watch dd1e1edb0001 (they page on the
    planned stops). READBACK: hermes cron list shows both paused.
 2. Stop the importers. docker exec gbrain-cron-1 rm -f /state/ARMED, then wait until no job holds its lock:
    READBACK (all three): docker exec gbrain-cron-1 test ! -e /state/ARMED && echo disarmed;
      PG -d postgres -c "select count(*) from pg_locks where locktype='advisory' and classid=7271 and objid in
        (621753650,480409263,854836907) and granted" -> 0   (crc32 of job:nightly-sync, job:pg-backup, job:deploy-parity:
        gbrainjob's per-job DB locks; 1952256129 = the cron instance lock, held while the container runs: ignore it);
      for each job, the receipt docker exec gbrain-cron-1 cat /state/results/<job>.json has "ended" after its "started"
      and no newer start since (gbrainjob writes the receipt at the end of a run).
    Then stop the cron container: cd $STACK && ./gbrainctl compose --host studio --allow-prod -- stop cron
    READBACK: docker ps shows gbrain-cron-1 Exited; PG -d postgres -c "select application_name, client_addr, count(*)
    from pg_stat_activity where datname='gbrain' and backend_type='client backend' group by 1,2" lists only the server's
    postgres.js pool (and your psql). Anything else (a host `gbrain` CLI, a books import): stop it before step 3.
    Disk-backed writers (inbox-filer + capture journal, session export, workflow-observer export, media-brain-bridge)
    keep writing FILES; the first nightly after the window imports them (step 18).
 3. Fence blue. One file, one call; no role changes.                                                       [0 s]
    PG -d gbrain -f - < $V31/50-fence.sql
    PG -d gbrain -c "select t85_fence_on('$CARD')"
    READBACK: t85_fence_on -> 48; PG -d gbrain -c "select * from t85_fence_status()" -> 48|0|22|t (fenced 48, unfenced
      0, allowlisted present 22, DDL fence on; the live counts may differ by a table, the 0 and the t must not);
      roles unchanged: PG -d postgres -c "select rolname, oid=10, rolsuper from pg_roles where rolname like 'gbrain%'"
      -> gbrain|t|t, gbrain_repl, gbrain_repl_studio (as before step 3);
      ~/gbrain/rail.sh search "incident review prism" -> rows (reads open); curl -s 127.0.0.1:8199/health -> ok.
      Probes as the application over TCP (51-fence-probe.sh runs these and 12 more in the rehearsal; on live, these):
      PGPASSWORD from $STACK/secrets/pg-password, psql -h 127.0.0.1 -p $GBRAIN_PG_PORT -U gbrain -d gbrain:
      "insert into pages(slug) values('x')"  -> ERROR gbrain maintenance fence (CARD): INSERT on public.pages refused
      "create table t(x int)"                -> ERROR gbrain maintenance fence (CARD): DDL CREATE TABLE refused
      "alter table pages disable trigger all" -> ERROR gbrain maintenance fence (CARD): DDL ALTER TABLE refused
      "insert into mcp_request_log(operation,status) values('t85_fence_probe','success')" -> INSERT 0 1, then
      "delete from mcp_request_log where operation='t85_fence_probe'" -> DELETE 1 (the allowlist is open).
      Nothing content-bearing is written by them.
 4. Snapshot (authoritative; no content can change after this until cutover).                       [205 s]
    docker exec gbrain-pg pg_dump -Fc -Z1 -U gbrain -d gbrain -f /var/lib/postgresql/data/t155-blue-fenced.dump
    READBACK: size > 13 GB (13,435,578,123 B in v3.1); write BLUE_FP in the receipt:
    PG -d gbrain -c "select count(*)||' '||md5(string_agg(source_id||'/'||slug||':'||coalesce(content_hash,''),','
    order by source_id,slug)) from pages where deleted_at is null"   (R1 compares against it)
 5. Restore green as the owner, without owners or ACLs (OID 10 owns everything, default ACLs = a fresh install's).
                                         [909 s, measured end; it includes the HNSW build over the old vectors]
    Do NOT leave idx_chunks_embedding out of the restore (t_bb653184 item 4): apply-migrations replays CREATE INDEX IF
    NOT EXISTS idx_chunks_embedding before its migrations and rebuilds it in 6c, where the 5-minute statement_timeout
    cancelled the replay in the rehearsal (RESULT.md section 5).
    PG -d postgres -c "create database gbrain_v060"
    docker exec gbrain-pg pg_restore -j4 -O -x -U gbrain -d gbrain_v060 /var/lib/postgresql/data/t155-blue-fenced.dump
    READBACK: 0 lines "pg_restore: error"; PG -d gbrain_v060 -c "select (select value from config where key='version'),
    count(*), pg_get_userbyid((select datdba from pg_database where datname=current_database())) from pages" =
    147 | blue's count | gbrain; the step-4 fingerprint on gbrain_v060 = BLUE_FP.
 6. Build green: v0.60's own rebuild (30-green.sh is the rehearsed form). DB=gbrain_v060.
                                             [v3.1 1,178 s: 6c 324 s, 6e 850 s; the outside read: 2,656 s]
    a. PG -d gbrain_v060 -c "select t85_fence_off()"  (green inherited blue's fence; only green is lifted)
       READBACK: t85_fence_status() -> 0|48|22|f
    b. PG -d gbrain_v060 -c "update config set value='145' where key='version' and value='147' returning value" -> 145
    c. G060 /app/src/cli.ts apply-migrations --yes --mode off --no-autopilot-install
       READBACK: version 344; the log names "pages_live_origin_key deferred ... 29 duplicate-origin group(s)"
    d. PG -d gbrain_v060 -c "drop index if exists idx_chunks_embedding"
       READBACK: select count(*) from pg_indexes where indexname='idx_chunks_embedding' -> 0
    e. G060 /app/src/cli.ts projections drain --concurrency 8
       READBACK: "N rebuilt, 0 superseded, 0 failed, 0 remaining"
    f. Vector census (ruling 1: nothing carried). READBACK: select count(embedding) from content_chunks -> 0
       (rehearsed: 0 of 1,040,319); pages sealed = total; select count(*) from page_projection_jobs -> 0.
    g. G060 /app/src/cli.ts embed --stale --dry-run --json -> would_embed = the population (rehearsed 1,034,601; live may
       differ by the window's last imports), failures 0; 41-stale-reconcile.sql: would_embed_expected = would_embed.
 7. Full re-embed by v0.60's own path (the long step; METERED; the owner's waiver).   [v3 mock 1,010 s; live est. ~1.8 h]
    G060K /app/src/cli.ts embed --stale --max-usd $CAP      (detached, see G060K)
    Stop: docker stop gbrain-t155-embed (SIGTERM; rehearsed). Resume: run the same command again; it embeds only what is
    still stale. A rate-limit wall or the cap stops it with work left: re-run (t85/v3/RESULT.md "Live embed estimate").
    Expect: 651.8 M tokens, 58,201 requests, ~$84.73, about 1.8 h at the measured 10 requests in flight (range 1.1 h at
    the key's 10 M TPM limit to ~3.5 h if latency is twice the fitted model).
    Watch: `docker logs -f gbrain-t155-embed` ([embed.pages] done/total; the total grows as pages are re-counted:
    trust the chunk count, not the percent). A 429 is retried up to 5 times with ~45-75 s waits, then that page is
    counted failed and stays stale: the next run takes it. After a stop of an ACTIVE run the next run sat twice with 10
    idle sessions and no requests for >= 88 s (rehearsed, cause not isolated); if a resumed run shows no progress for
    3 minutes, docker stop it and start it again (the run after that resumed at once in both drills).
    READBACK: G060 ... embed --stale --dry-run --json -> would_embed 0, failures 0; PG -d gbrain_v060 -c "select
    count(*) filter (where modality='text'), count(embedding), count(*) filter (where embedding is not null and
    model='openai:text-embedding-3-large'), count(embedding_input_hash) from content_chunks" -> with_vector =
    labelled = input_recorded = text chunks minus the embed_skip chunks (5,718 rehearsed).
 8. Index and statistics (31-green-index.sh).                                     [v3: HNSW 754 s, analyze 22 s]
    PG -d gbrain_v060 -c "set maintenance_work_mem='7GB'" -c "set max_parallel_maintenance_workers=2" -c "create index
      idx_chunks_embedding on content_chunks using hnsw (embedding vector_cosine_ops)"
    READBACK: pg_index indisvalid = t, indisready = t for idx_chunks_embedding; select count(*) from pg_index where not
    indisvalid -> 0.
    PG -d gbrain_v060 -c "vacuum analyze content_chunks" -c "vacuum analyze pages"
    READBACK: pg_stat_user_tables for both: analyzed t, n_dead_tup ~0.
 9. Schema. PG -d gbrain_v060 -f - < $V31/73-schema-cleanup.sql; replace the two whitespace-only functions with the
    fresh text; compare with a throwaway fresh init (72-schema.sh does all three; on live, init t155_fresh with G060
    init as 70-fresh.sh does, dump it, drop it).
    READBACK: 71-schema-compare.py fresh vs green -> 6 tables equal_after_normalization (column order), EXTENSION
    pg_stat_statements + COMMENT, INDEX pages_live_origin_key only_fresh, the t85_fence_* functions (gone at step 18),
    changed_real 0; owners and ACLs (72-schema.sh acl_lines) only_fresh 0, only_green 0.
10. Fence green and read it as the application (nothing serves it yet).                                       [3 s]
    PG -d gbrain_v060 -c "select t85_fence_on('$CARD')"
    READBACK: t85_fence_status() -> 170|0|27|t after step 9 (174|0|27|t in the v3.1 rehearsal, which skipped step 9);
    as the app (step-3 psql line, -d gbrain_v060): "select count(*) from pages" = blue's count; the insert probe ->
    gbrain maintenance fence. v0.60 `serve` and `serve --http` run as the owner under this fence (rehearsed, RESULT.md
    section 3): both start and stay up, /health 200, MCP search over stdio and over HTTP; they log refused best-effort
    writes (persistence-consumer heartbeat, last-retrieved write-back, a periodic config write): expected, non-blocking.

CUTOVER
11. Stop blue's server: cd $STACK && ./gbrainctl compose --host studio --allow-prod -- stop server
    READBACK: docker ps: gbrain-server-1 not running (cron stopped since step 2); PG -d postgres -c "select count(*)
    from pg_stat_activity where datname in ('gbrain','gbrain_v060') and backend_type='client backend' and
    pid<>pg_backend_pid()" -> 0 (else the next step terminates them).
12. Rename (one transaction, connections refused while it runs): $V31/80-rename.sh's statements, as PG():    [0 s]
    alter database gbrain with allow_connections false; alter database gbrain_v060 with allow_connections false;
    terminate leftover sessions of both; begin; alter database gbrain rename to gbrain_v048; alter database gbrain_v060
    rename to gbrain; commit; alter database gbrain with allow_connections true  (gbrain_v048 stays closed).
    If the rename fails it rolls back: reopen gbrain (alter database gbrain with allow_connections true) and stop.
    READBACK: PG -d postgres -c "select pg_current_wal_lsn()" -> write RENAME_LSN in the receipt;
    PG -d postgres -c "select oid, datname, datallowconn from pg_database where datname like 'gbrain%'" -> write the
    OIDs; PG -d gbrain -c "select value from config where key='version'" -> 344.
    Then move the live checkout: git -C $STACK fetch && git -C $STACK checkout --detach P
    READBACK: git -C $STACK log -1 --format=%H = P; grep revision $STACK/hosts/studio.toml = M.
13. Start NEW: cd $STACK && ./gbrainctl up --host studio --allow-prod
    READBACK: ./gbrainctl status --host studio: server and cron revision = M; curl -s 127.0.0.1:8199/health -> ok;
    gbrain-pg was not recreated (docker inspect gbrain-pg --format '{{.State.StartedAt}}' unchanged from step 2);
    /state/ARMED still absent in the new cron container (the volume carries it): docker exec gbrain-cron-1 test ! -e
    /state/ARMED && echo disarmed.
14. Acceptance on live green, still fenced (rollback R1 is still the rename back):
    - rail: ~/gbrain/rail.sh search "incident review prism" -> rows; a reranked row shows score + fused_score
    - prefetch: a gateway turn's "## Local Docs (gbrain)" block shows fused values (0.5..1.3), never 1000%+
    - hermes-home scripts/grounding.sh "<question>" -> N chunks
    - digest dry proof: import _collect_health()/render_digest() from the live file (never run the cron by hand)
    - the step-3 app probes on `gbrain` -> refused (the insert, the create table); a vector search returns rows
    Any failure: R1.
15. Standby (ruling 4; rehearsed on a real pg16 standby: t85/v3 57-standby-drill.sh).
    On nas-fleet, in its P checkout: ./gbrainctl standby repin --host nas-fleet (recreates the standby's server/cron at
    M; they stay stopped there).
    READBACK on nas-fleet (docker exec <its pg> psql -U gbrain -d postgres):
      select pg_is_in_recovery() -> t;
      select pg_last_wal_replay_lsn() >= '<RENAME_LSN>'::pg_lsn -> t   (wait and re-read while f; a paused or broken
        replay stays f: the drill proves the check catches it);
      select oid, datname from pg_database where datname like 'gbrain%' -> the same OIDs as step 12 on the Studio;
      docker image inspect of its server/cron images -> revision M on both hosts (Studio: gbrainctl status);
      PG -d postgres -c "select slot_name, active, wal_status from pg_replication_slots" on the Studio -> active t,
      wal_status reserved. wal_status lost -> ./gbrainctl standby seed --reseed on nas-fleet (~10 min), then re-read.

POINT OF NO RETURN
16. Lift the fence on green. Before this line, rollback is R1 (rename back; nothing on green has been accepted that blue
    lacks). After it there is NO rollback: fix forward. Blue (gbrain_v048, closed) is kept 7 days and the pre-upgrade
    dump stays, for reference and for manual recovery of a specific page, not as a rollback target.     [0 s]
    PG -d postgres -c "select now()" -> write LIFT in the receipt
    PG -d gbrain -c "select t85_fence_off()"
    READBACK: t85_fence_off -> the fenced count (170 after step 9); t85_fence_status() -> 0|170|27|f; curl health ok
    (no reconnect: the server's role never changed); the server's log stops showing fence refusals.
17. Explicit post-cutover check (nothing is re-armed yet):
    - G060 against gbrain: embed --stale --dry-run --json -> would_embed 0, failures 0
    - one MCP write and its removal through the live server as an agent would: put_page of a probe page, read it back,
      delete it (or `gbrain put` / `delete` in gbrain-server-1) -> both rc 0, probe gone
    - ./gbrainctl status --host studio -> STATUS=ok; health ok; rail search rows
    Any failure here: fix forward (the window stays open, the nightly stays disarmed).
18. Re-arm and close.
    docker exec gbrain-cron-1 touch /state/ARMED; docker exec gbrain-cron-1 gbrainjob run nightly-sync
    READBACK: GBRAINJOB job=nightly-sync result=ok (the extract-links warning is known and non-fatal); a new ingest_log
    row; a file written during the window is a page now (spot-check one inbox/capture-journal file by slug).
    The nightly embeds what it imports (keyed cron): expected small; the stale check after it -> would_embed 0.
    PG -d gbrain -f - < $V31/74-fence-drop.sql
    READBACK: fence_triggers_left 0, fence_event_trigger_left 0, fence_functions_left 0; pg_roles unchanged from step 3
    (gbrain oid 10 superuser, gbrain_repl, gbrain_repl_studio).
    Resume crons 70c54de14efe and dd1e1edb0001. READBACK: nas-fleet `./gbrainctl standby status` -> FRESH ELIGIBLE=yes;
    gbrain-stack-watch green on its next tick. Swaps are allowed again from here.
AFTER (owner)
19. Origin twins (as v2 decided): in gbrain-cron-1, `gbrain repair origin-twins --source default` (preview, writes
    nothing), read it, then its apply (builds pages_live_origin_key). Must run on the source's owner host (the cron).
    READBACK: the preview lists 29 groups / 58 pages (live may differ); after apply select count(*) from pg_indexes
    where indexname='pages_live_origin_key' -> 1.
20. Day 7: DROP DATABASE gbrain_v048; delete t155-blue-fenced.dump. The July backup tables and
    mcp_request_log.stage_timing go with gbrain_v048 (they are in the pre-upgrade dump and restic). The pre-upgrade dump
    on ace-media stays until the owner releases it.

ROLLBACK
 R1 (any time before step 16; nothing is lost: green accepted no content write, disk writers are still queued as files)
    cd $STACK && ./gbrainctl compose --host studio --allow-prod -- stop server cron
    rename back with $V31/80-rename.sh's statements mirrored (gbrain -> gbrain_v060, gbrain_v048 -> gbrain)
    git -C $STACK checkout --detach <today's commit>; ./gbrainctl up --host studio --allow-prod
    PG -d gbrain -c "select t85_fence_off()"; PG -d gbrain -f - < $V31/74-fence-drop.sql
    docker exec gbrain-cron-1 touch /state/ARMED; resume the two crons.
    READBACK: version 147; the page fingerprint (step 4 query) = BLUE_FP; v0.48 search rows; a v0.48 put + delete rc 0.
    Rehearsed (v3.1): rename back 0 s, serving 147, BLUE_FP unchanged, v0.48 CLI/MCP stdio/MCP over HTTP search 5 rows,
    put refused while fenced; fence off + 74 on blue 1 s, then a v0.48 put and delete rc 0.
    Green (now gbrain_v060) is dropped once the cause is understood.
 After step 16: no rollback. Fix forward on green. Blue is reference only.
