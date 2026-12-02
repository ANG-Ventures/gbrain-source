gbrain v0.48.2 -> v0.60.785 live upgrade, RUNBOOK v2 (card t_f628f63e). Operator steps on the Mac Studio, in order.
Each step ends in a READBACK; do not start the next step until the readback matches. Rehearsed end to end on ace-media
(t85/v2/90-e2e.sh); the times in [brackets] are that run's (32 cores; the live postgres container is capped at 2 CPUs
and 14 GB, so expect the restore, drain and index steps to take up to ~3x longer on the Studio).
Two rollback paths, R1 and R2, are at the end. R1 is lossless and needs no replay. R2 replays the pages green took.

Names used below
  STACK = ~/gbrain-stack-live/deploy/stack        V2 = ~/gbrain-upgrade-v2 (a copy of gbrain-source t85/v2 at this branch)
  OLD   = 7969d9685cfb (today's pin)              NEW = the merge commit of gbrain-source PR #20 (v0.60.785 + fork)
  CARD  = t_f628f63e
  PG()  { docker exec -i gbrain-pg psql -X -At -v ON_ERROR_STOP=1 -U gbrain "$@"; }
  G060() { # the NEW build, one-off, on the stack network, against database $DB, with NO embedding key (no metered call)
    docker run --rm -i --network gbrain_default --entrypoint sh -e GBRAIN_HOME=/tmp/gh -e DB="${DB:?}" \
      -v "$STACK/secrets/pg-password:/run/secrets/pg-password:ro" -v "$V2:/v2:ro" "gbrain-server:${NEW:0:12}-arm64" -c \
      'P=$(bun -e "process.stdout.write(encodeURIComponent(require(\"fs\").readFileSync(\"/run/secrets/pg-password\",\"utf8\").trim()))");
       export DATABASE_URL="postgresql://gbrain:$P@postgres:5432/$DB?sslmode=disable"; exec bun "$@"' _ "$@"; }
  (G060 uses an EMPTY GBRAIN_HOME on purpose: the live ledger ~/gbrain/.gbrain/migrations/completed.jsonl is empty and
   gbrain-server-1 has none, so apply-migrations runs every orchestrator in both cases; the rehearsal did the same.)

PRE-WINDOW (nothing user-visible)
 0. Land and build.
    a. hermes-agent: proposed/hermes-agent-gbrain_recall.patch merged, gateways restarted. It is correct on v0.48 too.
       READBACK: grep -n "def gate_score" ~/.hermes/runtime/hermes-agent/plugins/memory/mem0/gbrain_recall.py
    b. gbrain-source: PR #20 merged (--method merge) WITH proposed/deploy-stack-maintenance-fence.patch; hosts/studio.toml
       and hosts/nas-fleet.toml pinned to NEW in the same PR; `./gbrainctl build --host studio` and on nas-fleet.
       $STACK and nas-fleet's stack_dir checked out at NEW (the tooling with the maintenance fence; the running
       containers stay OLD until step 13).
       READBACK: for r in OLD NEW: docker image inspect gbrain-server:<r12>-arm64 gbrain-cron:<r12>-arm64 --format
       '{{index .Config.Labels "org.opencontainers.image.revision"}}' prints the full sha (both revisions present).
    c. Disk: green needs ~40 GB beside blue's 30 GB, plus the snapshot (~9 GB).
       READBACK: docker exec gbrain-pg df -h /var/lib/postgresql/data  (3.7 T free on 2026-12-02)
    d. cp -r <this branch>/t85/v2 $V2.

THE WINDOW
 1. Open it on BOTH hosts: printf '{"card":"%s","reason":"gbrain v0.60 upgrade","since":"%s"}\n' "$CARD"
    "$(date -u +%FT%TZ)" > "$STACK/MAINTENANCE"  (and the same on nas-fleet's stack_dir).
    Pause the crons gbrain-stack-watch 70c54de14efe and gbrain-standby-watch dd1e1edb0001.
    READBACK: on nas-fleet `./gbrainctl standby status --host nas-fleet` -> "ELIGIBLE=no reason=maintenance window
    t_f628f63e open on this host"; a swap preflight from either side is "Refused ... open maintenance window".
 2. Stop the importers. docker exec gbrain-cron-1 rm -f /state/ARMED; wait for any job in flight to end.
    READBACK: docker exec gbrain-cron-1 sh -c 'test ! -e /state/ARMED && ! pgrep -f "gbrainjob run" && echo idle' -> idle;
    on the host `pgrep -fl "gbrain (import|sync)|books-import"` prints nothing.
    From here disk-backed writers (inbox-filer + capture journal, session export, workflow-observer export,
    media-brain-bridge) only write files; green's first nightly (step 17) imports them.
 3. Fence blue. PG -d gbrain -f - < $V2/50-fence.sql; PG -d gbrain -c "select t85_fence_on('$CARD')"   [<1 s]
    READBACK: PG -d gbrain -c "select * from t85_fence_status()" -> fenced|unfenced (rehearsal 48|22);
    PG -d gbrain -c "update pages set title=title where id=(select min(id) from pages)" -> ERROR: gbrain maintenance
    fence (t_f628f63e): UPDATE on pages refused; one search through the rail still returns rows (reads are open);
    curl -s 127.0.0.1:8199/health -> ok.
 4. Snapshot (authoritative; nothing content-wise can change after this until cutover).
    docker exec gbrain-pg pg_dump -Fc -Z1 -U gbrain -d gbrain -f /var/lib/postgresql/data/t85-blue-fenced.dump  [222 s]
    READBACK: size > 8 GB; PG -d gbrain -c "select count(*)||' '||md5(string_agg(source_id||'/'||slug||':'||
    coalesce(content_hash,''),',' order by source_id,slug)) from pages where deleted_at is null" -> write it in the
    receipt as BLUE_FP (R1 compares against it).
 5. Restore green. PG -d postgres -c "create database gbrain_v060"; docker exec gbrain-pg pg_restore -j4 -U gbrain
    -d gbrain_v060 --no-owner --role=gbrain /var/lib/postgresql/data/t85-blue-fenced.dump               [418 s]
    READBACK: 0 lines "pg_restore: error"; PG -d gbrain_v060 -c "select (select value from config where key='version'),
    count(*), (select count(embedding) from content_chunks) from pages" = 147 and blue's counts.
 6. Build green (DB=gbrain_v060), each line in order:            [a+b 1 s, c 360 s, e 241 s, f 175 s, g 616 s, h 82 s, i 57 s]
    a. PG -d gbrain_v060 -c "select t85_fence_off()"               (green inherited blue's fence; only green is lifted)
    b. PG -d gbrain_v060 -c "update config set value='145' where key='version' and value='147' returning value" -> 145
       (the fork's own v146/v147 hold upstream's numbers)
    c. G060 /app/src/cli.ts apply-migrations --yes --mode off --no-autopilot-install
       READBACK: version 344; the log names "pages_live_origin_key deferred: ... 29 duplicate-origin group(s)"
    d. PG -d gbrain_v060 -c "drop index if exists idx_chunks_embedding"   (the next updates are not HOT)
    e. PG -d gbrain_v060 -f - < $V2/20-label-correct.sql
       READBACK: label_fix_rows 959867 (live may be slightly different); labels_after: one label, openai, all with a
       text hash; config audit.t85_embedding_label_correction present
    f. G060 /v2/21-stamp.ts
       READBACK: census lists only "stamp" and "G3_page_updated_after_vector"; stamped = census stamp
    g. G060 /app/src/cli.ts projections drain --concurrency 8
       READBACK: "N rebuilt, 0 superseded, 0 failed, 0 remaining"
    h. PG -d gbrain_v060 -c "set maintenance_work_mem='7GB'" -c "set max_parallel_maintenance_workers=2" -c "create
       index idx_chunks_embedding on content_chunks using hnsw (embedding vector_cosine_ops)"   (shm 8 GB on live: ok)
    i. PG -d gbrain_v060 -c "vacuum analyze content_chunks" -c "vacuum analyze pages"
 7. Verify green against blue (blue is fenced; reading it is fine).
    Create t85_blue on green and fill it from blue exactly as 30-green.sh "phase verify" does (COPY binary), then
    PG -d gbrain_v060 -f - < $V2/40-verify.sql; then drop table t85_blue.                    [68 s]
    READBACK (all must hold): V1 not_in_blue 0; V2 page_changed 0, text_changed 0, source_changed 0, vector_changed 0;
    V2b kept_with_other_vector 0; V4 one label, recorded = count, pages sealed = total, queue 0.
    G060 /app/src/cli.ts embed --stale --dry-run --json -> would_restamp 0, failures 0, and
    PG -d gbrain_v060 -f - < $V2/41-stale-reconcile.sql -> would_embed_expected = would_embed.
 8. Schema. PG -d gbrain_v060 -f - < $V2/73-schema-cleanup.sql; replace the two whitespace-only functions with the
    fresh text (72-schema.sh does both and the compare; on live, init a throwaway DB t85_fresh with G060 init as
    70-fresh.sh does, dump it, then drop it).
    READBACK: 71-schema-compare.py fresh vs green -> only: 6 tables equal_after_normalization (column order),
    EXTENSION pg_stat_statements + COMMENT, INDEX pages_live_origin_key (only_fresh), and the 5 t85_fence_* functions
    (gone at step 18). changed_real 0.
 9. Fence green before it serves: PG -d gbrain_v060 -c "select t85_fence_on('$CARD')"
    READBACK: t85_fence_status() fenced > 0.
10. Pre-cutover acceptance on green (read only): DB=gbrain_v060 G060 /app/src/cli.ts search "incident review prism"
    --limit 5 --json -> rows (keyword arm; no key in G060). The vector arm is proved by step 7 V2 (same vectors).

CUTOVER
11. Stop blue's clients: ./gbrainctl compose --host studio -- stop server cron
    READBACK: docker ps shows gbrain-server-1 and gbrain-cron-1 not running; PG -d postgres -c "select count(*) from
    pg_stat_activity where datname='gbrain' and pid<>pg_backend_pid()" -> 0 (else the next step terminates them).
12. Rename (one transaction, connections refused while it runs):                                          [0 s]
    PG -d postgres -c "alter database gbrain with allow_connections false" -c "alter database gbrain_v060 with
      allow_connections false" -c "select pg_terminate_backend(pid) from pg_stat_activity where datname in
      ('gbrain','gbrain_v060') and pid<>pg_backend_pid()"
    PG -d postgres -c begin -c "alter database gbrain rename to gbrain_v048" -c "alter database gbrain_v060 rename to
      gbrain" -c commit
    PG -d postgres -c "alter database gbrain with allow_connections true"      (gbrain_v048 stays closed)
    READBACK: PG -d gbrain -c "select value from config where key='version'" -> 344; pg_database lists gbrain_v048
    with datallowconn f. Every caller still says `gbrain`; nothing to re-point.
13. Start NEW: ./gbrainctl up --host studio (pin = NEW since 0b).
    READBACK: ./gbrainctl status --host studio: server and cron revision = NEW; curl 127.0.0.1:8199/health -> ok.
14. Acceptance on live green, still fenced (rollback R1 is lossless until step 16):
    - rail: ~/gbrain/rail.sh search "incident review prism" -> rows; a reranked row shows score (logit) + fused_score
    - prefetch: a gateway turn's "## Local Docs (gbrain)" block shows 0.5..1.3 values (patched plugin), no 1000%+
    - hermes-home scripts/grounding.sh "<question>" -> N chunks
    - digest dry proof: import _collect_health()/render_digest() from the live file (never run the cron by hand)
    - docker exec gbrain-server-1 ls /gbrain/.gbrain/audit -> no rerank-health-state.json (v0.60 never writes it)
    Any failure: R1.
15. Standby. On the Studio: PG -d postgres -c "select slot_name, wal_status from pg_replication_slots".
    wal_status lost -> on nas-fleet ./gbrainctl standby seed --reseed (round 2: ~10 min). Then (re)create nas-fleet's
    server/cron at NEW per STANDBY.md.
    READBACK: on nas-fleet ./gbrainctl standby status -> STANDBY=FRESH ... ELIGIBLE=no reason=maintenance window
    (the marker is still there: correct), image revisions == primary pin NEW.

THE ROLLBACK DECISION POINT
16. Lift the fence on green: PG -d gbrain -c "select now()" -> write it in the receipt as LIFT;
    PG -d gbrain -c "select t85_fence_off()"
    READBACK: t85_fence_status() fenced 0. From now on a rollback is R2 (rename back + replay since LIFT).
17. Re-arm the importer: docker exec gbrain-cron-1 touch /state/ARMED; docker exec gbrain-cron-1 gbrainjob run
    nightly-sync
    READBACK: the job's result line ok (the extract-links warning is known and non-fatal); a new ingest_log row; the
    files written during the window are pages now (spot-check one inbox/capture-journal file by slug).
18. Close the window: PG -d gbrain -f - < $V2/74-fence-drop.sql; rm "$STACK/MAINTENANCE" (and on nas-fleet);
    resume crons 70c54de14efe and dd1e1edb0001.
    READBACK: fence_triggers_left 0, fence_functions_left 0; nas-fleet standby status -> FRESH ELIGIBLE=yes;
    gbrain-stack-watch green on its next tick.
AFTER (owner)
19. Embed the stale chunks (step 7's would_embed; ~$0.95 on the rehearsal numbers): gbrain embed --stale in the cron
    container. `gbrain repair origin-twins --source default` preview, then apply (builds pages_live_origin_key).
    Keep gbrain_v048 (closed) and the snapshot 7 days, then DROP DATABASE gbrain_v048 and delete the dump.

ROLLBACK
 R1 (any time before step 16; lossless: green accepted no content write, disk writers are still queued as files)
    ./gbrainctl compose --host studio -- stop server cron; rename back with the step-12 statements mirrored
    (gbrain -> gbrain_v060, gbrain_v048 -> gbrain); pin OLD back in hosts/studio.toml; ./gbrainctl up --host studio;
    PG -d gbrain -c "select t85_fence_off()"; PG -d gbrain -f - < $V2/74-fence-drop.sql; touch /state/ARMED;
    rm MAINTENANCE on both hosts after the standby reads FRESH at OLD.
    READBACK: version 147; the page fingerprint (step 4 query) = BLUE_FP. Rehearsed: rename 0 s, fingerprint equal,
    v0.48 search rows (evidence/e2e).
 R2 (after step 16): R1's steps, and before re-arming blue's cron run 81-rollback-replay.sh's logic: list the pages
    green wrote since LIFT (updated_at or deleted_at > LIFT), read each with the NEW build (`get <slug>
    --include-content`, against gbrain_v060 opened for it), write each with the OLD build (`put`, or `delete`) into
    `gbrain`. READBACK: "replay check: N equal, 0 different". Rehearsed: create + update + delete -> 3 equal, 0 different,
    4 s. Derived rows (links, timeline, facts) are rebuilt by blue from those pages; operational rows are not replayed.
