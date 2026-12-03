gbrain v0.48.2 -> v0.60.785 live upgrade, RUNBOOK v3.2 (card t_d6ce2b68). Operator steps on the Mac Studio, in order.
v3.2 = v3.1 (t85/v3.1 @ ef204e49) with the fixes of the third independent read (upgrade-review-v3.1.md, card
t_05e1efd2: "do not run v3.1"). The design is unchanged and the read confirmed it: the trigger fence, no vector carry,
the lift as the point of no return, startup writes are derived link maintenance that change no page. What v3.2 changes
is the operator procedure at its edges: the steps that failed are now SCRIPTS that read the state first and act on it.
Each step ends in a READBACK; do not start the next step until it matches. RESULT.md has the rehearsal evidence per
fix (t85/v3.2/evidence). One page: CHECKLIST.md.

What changed from v3.1 (fix numbers = the card's)
  1  Step 7 is ONE launcher, embed-launch.sh: --catch-up (v0.60 otherwise stops at its 30-minute work budget, rc 11
     time_budget); ONE $100 authorization across every run and resume (a spend ledger; each run gets --max-usd = what
     is left; under $1 left it refuses); before the key is read, the database is asserted by current_database() AND
     OID and named only by GBRAIN_DATABASE_URL, and the OpenAI endpoint gbrain resolves must be api.openai.com; the
     previous named container is removed before a relaunch, its log kept.
  2  Cutover and rollback are cutover.sh / rollback.sh. Both read the state first (databases by OID, names, connection
     flags, schema versions; server/cron state and revision; STACK checkout and pin; ARMED; hermes crons; nas-fleet's
     canonical checkout and containers; the swap freeze) and do only what is not done. The rename is ONE transaction
     (close, end sessions, rename, reopen, commit): an interruption at any statement leaves the databases as they were,
     and a re-run finishes it. rollback.sh works from after step 11, 12, 13, 14 and 15. `up` only through up_guarded:
     refused unless the database named gbrain has the schema the pinned image expects (M: green's OID + 344, OLD:
     blue's OID + 147), and it never recreates postgres.
  3  Standby: P goes into nas-fleet's CANONICAL stack dir (~/gbrain-standby/deploy/stack: gbrainctl resolves there)
     at step 15, from its build checkout; `standby status --host nas-fleet` everywhere (without --host it exits 64);
     no swap for the whole window: swap-freeze.py holds the swap lock on BOTH hosts from step 1 to step 18.
  4  First nightly: nightly-first.sh runs `gbrainjob run nightly-sync` while still DISARMED, requires a fresh ok
     receipt AND that every file queued during the window is a page (per root, by count), THEN arms.
  5  Preflight: step 0b blocks the window when the two score lines are absent (preflight.sh check0b); each cron's
     armed/paused state is recorded before the window and rollback restores exactly that; the restore keeps the old
     HNSW index (as v3.1 ruled); step 6c fails closed (schema-replay-check.sh); nothing else large runs on gbrain-pg
     during steps 5 to 8.

Not taken (operator ruling, card t_d6ce2b68)
  - A production-shaped Compose and promotion rehearsal on the exact release images before booking.
  - A WAL-slot sizing study (the read: slot cap 8 GB, safe WAL about 8.59 GB; step 15 reads wal_status and reseeds on
    `lost`, as v3.1).
  - Moving the origin-twins repair: it stays step 19, after the window.
  The window is booked at 6.5 h, not 5.5 h (the read's 5 h 3 m timed estimate excludes failure and recovery costs).

Names used below
  STACK_ROOT = ~/gbrain-stack-live, STACK = $STACK_ROOT/deploy/stack (live checkout; stays at today's tooling until 12)
  NEXT  = ~/gbrain-stack-next/deploy/stack (a second checkout at P, for build and the green build only)
  V32   = ~/gbrain-upgrade-v32 (a copy of t85/v3.2 of this branch); W = ~/gbrain-upgrade-v32/window (receipts:
          W/state.env is the ONE receipt file the scripts read and write; W/window.log every line they printed)
  OLD   = 7969d9685cfb (today's pin)   M = the merge commit of gbrain-source PR #20   P = the pin PR's merge commit
  CARD  = t_d6ce2b68
  NAS   = nas-fleet. Canonical checkout ~/gbrain-standby (stack dir ~/gbrain-standby/deploy/stack). Build checkout
          ~/gbrain-standby-next at P, with a branch t85-pin = P (the canonical fetches P from it at step 15).
  PG()  { docker exec -i gbrain-pg psql -X -At -v ON_ERROR_STOP=1 -U gbrain "$@"; }      (local socket: trust on live)
  G060()  # NEW build, one-off, on the stack network, as gbrain, NO embedding key. GBRAIN_HOME is $W/gh060 (made at 0f),
          # the same dir every G060 call and shared-skills-off.sh mount: gbrain keeps its upgrade-migration ledger there,
          # which step 14's `apply-migrations --list` reads (a fresh home lists 0.53.0 pending: RESULT 6c-optout).
    docker run --rm -i --network gbrain_default --entrypoint sh -e GBRAIN_HOME=/tmp/gh -v "$W/gh060:/tmp/gh" -e DB="${DB:?}" \
      -v "$STACK/secrets/pg-password:/run/secrets/pg-password:ro" -v "$V32:/v32:ro" "gbrain-server:${M:0:12}-arm64" -c \
      'P=$(bun -e "process.stdout.write(encodeURIComponent(require(\"fs\").readFileSync(\"/run/secrets/pg-password\",\"utf8\").trim()))\");
       unset DATABASE_URL; export GBRAIN_DATABASE_URL="postgresql://gbrain:$P@postgres:5432/$DB?sslmode=disable"; exec bun "$@"' _ "$@"
  (G060K of v3.1 is gone: step 7 is embed-launch.sh.)

The fence and its two limits: unchanged from v3.1 (50-fence.sql; the operator accepted both; RUNBOOK v3.1 text).

PRE-WINDOW (nothing user-visible)
 0. Land, build, check.
    a. Score consumers (as v3.1): hermes-agent #660/#661 in the runtime tree, gateways restarted after.
    b. The two score printers, then the GATE:
       ~/gbrain/rail_render.py:44   r.get('fused_score', r.get('score', 0))  (operator's line)
       hermes-home scripts/grounding.sh:114  ch.get("fused_score", ch.get("score", ""))  (hermes-home#15379)
       bash $V32/preflight.sh check0b  -> "0b <file> fused_score_lines=N" with N >= 1 for both, receipt STEP0B=ok.
       Absent in either: rc 2, BLOCKED, the window does not start (read on 2026-12-03 01:00 PT: 0 and 0 -> BLOCKED).
    c. Merge-then-pin (as v3.1): merge PR #20 -> M; pin PR (studio.toml AND nas-fleet.toml revision = M) -> P.
       Studio: git -C $STACK_ROOT fetch (P in the object store, NOT checked out); check out P in NEXT; build from NEXT.
       nas-fleet: carry P in (no GitHub creds there) into the BUILD checkout, never the canonical one:
         git -C ~/gbrain-stack-next bundle create /tmp/p.bundle <P>    (on the Studio; scp it over)
         ssh nas-fleet 'git -C ~/gbrain-standby-next fetch /tmp/p.bundle && git -C ~/gbrain-standby-next checkout -q
           --detach P && git -C ~/gbrain-standby-next branch -f t85-pin P && cd ~/gbrain-standby-next/deploy/stack &&
           ./gbrainctl build --host nas-fleet'
       READBACK: each M image on each host has label revision = M; STACK and nas-fleet canonical still at today's
       commit (git -C $STACK_ROOT log -1; ssh nas-fleet git -C ~/gbrain-standby log -1); nas-fleet still has the OLD
       amd64 images (rollback after step 15 repins to them): docker image inspect gbrain-server:7969d9685cfb-amd64.
    d. Disk and shm (as v3.1).
    e. The authorization: CAP=100, the owner's single $100 (Discord 1577959777290555423) for ALL embed runs together.
       It lives in embed-launch.sh (CAP default 100). Nobody passes --max-usd by hand.
    f. cp -r <this branch>/t85/v3.2 $V32; mkdir -p $W/gh060 && chmod 777 $W/gh060   (G060's GBRAIN_HOME)
    g. Receipts: bash $V32/preflight.sh record <M> <P>
       READBACK (printed and in W/state.env): OLD_SHA, OLD_REV = OLD, M, P (refused unless P's two tomls pin M),
       NAS_OLD_SHA, nas-fleet t85-pin = P (refused otherwise), BLUE_OID, ARMED_PRE (armed today), VCRON_70c54de14efe
       and VCRON_dd1e1edb0001 (scheduled or paused: rollback restores exactly these), QUEUE_SINCE (the cron's
       last-nightly stamp: step 18 reconciles every file newer than it).
    h. Step 6c's accepted lines (schema-replay-check.sh): only "pages_live_origin_key deferred ... duplicate-origin
       group(s)". Shared skills, ruled (operator, card t_6c89c371): the default source is opted OUT on green at 6c
       (shared-skills-off.sh off; we do not use shared skills); undo: bash $V32/shared-skills-off.sh on.

THE WINDOW (booked 6.5 h)
 1. No swap, on either host, for the whole window: bash $V32/preflight.sh freeze
    It starts a holder of the swap lock (~/.local/state/gbrain-swap/.lock, the lock every `gbrainctl swap` start,
    resume and undo takes) on the Studio AND on nas-fleet, kept until step 18.
    READBACK: "FREEZE=held pid=..." for both, "freeze held on both hosts". `cd $STACK && ./gbrainctl swap status` ->
    SWAP=status open=- on both hosts. Every window script refuses while either holder is gone (a reboot loses it:
    hold again). Pause the hermes crons gbrain-stack-watch 70c54de14efe and gbrain-standby-watch dd1e1edb0001:
    hermes cron pause <id>. READBACK: bash $V32/preflight.sh state shows both paused.
 2. Stop the importers (as v3.1: rm /state/ARMED, wait for the three job locks to clear and the receipts to end, stop
    the cron container with --allow-prod, only the server's pool on gbrain). ARMED_PRE was recorded at 0g.
 3. Fence blue (as v3.1, 50-fence.sql + t85_fence_on). READBACK as v3.1 (48|0|22|t; app probes refused).
 4. Snapshot (as v3.1), then: bash $V32/preflight.sh bluefp -> receipt BLUE_FP (R1 and step 5 compare against it).
 5. Restore green (as v3.1; the old HNSW index stays in the restore, as v3.1 ruled). Then:
    bash $V32/preflight.sh green -> receipt GREEN_OID (the scripts identify green and blue by OID from here on).
    FROM HERE TO THE END OF STEP 8 NOTHING ELSE LARGE RUNS ON gbrain-pg: no probe, no ad-hoc dump or restore, no index
    build or scan of another database, no `gbrain` CLI against blue. The read's concurrent probe OOM-killed the scratch
    postgres (2 CPU, 14 GiB). Watch `docker stats --no-stream gbrain-pg` between steps; memory near the limit: wait.
 6. Build green (as v3.1), with 6c fail-closed and the 0h ruling (the default source opted OUT of shared skills):
    6c. DB=gbrain_v060 G060 /app/src/cli.ts apply-migrations --yes --mode off --no-autopilot-install 2>&1 | tee $W/6c.log;
        echo "rc=${PIPESTATUS[0]}"      (log 1: the schema replay 145 -> 344)
        bash $V32/schema-replay-check.sh $W/6c.log <rc of log 1>     (no ACCEPT_6C)
          -> "6c=STOP schema replay reported:" with exactly ONE line, "[shared-skills] action_required. 1 source(s)
             need host action ..." (the line the opt-out answers). Any other line, or rc != 0: STOP for real.
        bash $V32/shared-skills-off.sh off
          asserts current_database() = gbrain_v060 AND its OID = GREEN_OID first (as embed-preflight), then
          `gbrain sources shared-skills default off` (one write: sources.config.shared_skills=false on green), reads back
          -> "DBASSERT=ok", "SHARED_SKILLS=off source=default configured=false", receipt SHARED_SKILLS_DEFAULT=off
        DB=gbrain_v060 G060 /app/src/cli.ts apply-migrations --yes --mode off --no-autopilot-install 2>&1 | tee $W/6c-2.log;
        echo "rc=${PIPESTATUS[0]}"      (log 2: "[shared-skills] No source needs host action")
        bash $V32/schema-replay-check.sh $W/6c-2.log <rc of log 2>   (no ACCEPT_6C)
        READBACK: log 2 -> "6c=ok"; version 344.
        Not shorter: the opt-out cannot go before the first apply-migrations. On the 145 schema the gbrain CLI replays
        145 -> 344 itself at connect, so the replay's lines land in the opt-out's output, not in 6c.log, and the
        check never reads them (rehearsed: RESULT 6c-optout).
        6c=STOP: the window stops before any embed; R1 is trivial here (green is a copy nobody serves:
        drop it, unfence blue as R1 step 4, re-arm, resume crons, release the freeze).
    6a, 6b, 6d-6g: as v3.1.
 7. Full re-embed (METERED; the owner's single $100):
      bash $V32/embed-launch.sh start      -> PREFLIGHT=ok, EMBED=started run=<id> max_usd=<left>
      docker logs -f gbrain-t155-embed      (watch; [embed.pages] done/total)
      bash $V32/embed-launch.sh wait       -> SETTLED {...charged_usd...}, LEDGER ... left_usd=...
    start, in order: settles every finished run into the ledger (W/embed/ledger.jsonl) from that run's OWN budget audit
    (every reserve/record/release gbrain's tracker wrote; an attempt in flight at a stop is charged at its held
    ceiling); refuses when under $1 of the $100 is left; runs a keyless preflight container that asserts
    current_database() = gbrain_v060 with OID = GREEN_OID, schema 344, GBRAIN_DATABASE_URL the only database source,
    and the OpenAI endpoint gbrain resolves = https://api.openai.com/v1 (no OPENAI_BASE_URL, no provider_base_urls.openai,
    no DB-plane base URL); removes the previous stopped gbrain-t155-embed (its log is already in its run dir); starts
    the run detached with `embed --stale --catch-up --max-usd <left>`. The same preflight runs again inside the run
    container BEFORE the key file is read into its environment.
    Stop: docker stop gbrain-t155-embed, then embed-launch.sh settle. Resume: embed-launch.sh start (it embeds only
    what is still stale, under what is left). A rate-limit wall: wait, start again. After a stop of an ACTIVE run, if
    the resumed run shows no progress for 3 minutes, docker stop it and start again (v3 rule, unchanged).
    A run that stops with reason cost_cap, or a start that gbrain refuses with cost_cap_exceeded (its estimate of the
    rest is above what is left), or "authorization exhausted": STOP. The $100 is spent; the owner decides (R1 or more
    money). Never pass a cap by hand, never run the bare CLI.
    Expect: ~$84.73, 1.8 h at the measured concurrency (1.1 to 3.5 h).
    READBACK (as v3.1): stale dry-run would_embed 0, failures 0; vectors = text chunks minus embed_skip chunks;
    embed-launch.sh status -> charged_usd <= 100.
 8. Index and statistics (as v3.1), with the session limits set and READ in the same session:
    PG -d gbrain_v060 -c "set statement_timeout=0" -c "set lock_timeout=0" -c "set maintenance_work_mem='7GB'" \
      -c "set max_parallel_maintenance_workers=2" -c "show statement_timeout" -c "create index idx_chunks_embedding on
      content_chunks using hnsw (embedding vector_cosine_ops)"
    (no IF NOT EXISTS: an existing index is dropped at 6d; a hit would prove nothing about validity). Progress:
    PG -d postgres -c "select phase, blocks_done, blocks_total from pg_stat_progress_create_index".
    READBACK as v3.1 (indisvalid t, indisready t, 0 invalid; analyzed, n_dead_tup ~0).
 9. Schema (as v3.1).
10. Fence green (as v3.1). READBACK 170|0|27|t; reads as the app; insert FENCED.

CUTOVER (state-aware; every command can be re-run after an interruption, it reads where it is)
11. bash $V32/cutover.sh --through 11
    READBACK: "11: stop blue's server", "client sessions on blue+green: 0"; refuses if the cron runs or ARMED exists
    (step 2 not done) or the freeze is not held on both hosts.
12. bash $V32/cutover.sh --through 12
    Refuses unless both open databases are fenced (fenced>0, unfenced 0, ddl t) and the server is stopped. The rename
    is one transaction; a failure leaves both databases as they were ("transaction did not commit (rolled back)"):
    re-run. Then STACK -> P (git checkout --detach) and render.
    READBACK: receipt RENAME_LSN; databases: green's OID named gbrain open, blue's OID gbrain_v048 closed; gbrain schema
    344; STACK at P, studio.toml revision M.
13. bash $V32/cutover.sh --through 13
    up_guarded: refuses unless gbrain is green's OID at 344 and STACK pins M; starts every service but postgres with
    --no-deps; refuses if gbrain-pg's StartedAt moved; gbrainctl status STATUS=ok (server and cron revision = M);
    ARMED still absent.
14. Acceptance on live green, still fenced (as v3.1: rail, prefetch, grounding, digest dry, probes), plus two readbacks
    (G060, home $W/gh060, DB=gbrain):
      DB=gbrain G060 /app/src/cli.ts apply-migrations --list         -> "applied  0.53.0" (not applied_pending_host_work)
      DB=gbrain G060 /app/src/cli.ts doctor --json | python3 -c 'import json,sys; t=sys.stdin.read(); d=json.loads(t[t.find("{"):]);
        print("host_work_checks", [c["name"] for c in d["checks"] if (c.get("details") or {}).get("code")=="migration_host_work_pending"])'
                                                                 -> host_work_checks []   (by check code: a bare grep also
                                                                    hits the behavior_changes disclosure text)
    Any failure: R1.
    All pass: bash $V32/cutover.sh --accepted   (receipt STEP14=ok; --through 15 refuses without it)
15. bash $V32/cutover.sh --through 15
    On nas-fleet, in the CANONICAL checkout: fetch t85-pin from the build checkout, assert it is P, checkout --detach P;
    `gbrainctl standby repin --host nas-fleet` (server/cron recreated at M, stopped). Then waits until the standby is
    in recovery and has replayed past RENAME_LSN (refuses after REPLAY_TIMEOUT=600 s: a paused or broken replay never
    passes), compares the gbrain* databases (name=OID:allowconn) on both hosts, checks nas server/cron revision M and
    not running, `gbrainctl standby status --host nas-fleet` (FRESH, ELIGIBLE=yes), and prints the Studio slot
    (active t, wal_status reserved; `lost` -> ./gbrainctl standby seed --reseed --host nas-fleet, ~10 min, re-run).

POINT OF NO RETURN
16. Lift the fence on green. Before this line rollback is rollback.sh. After it there is NO rollback: fix forward.
    Record the lift FIRST (a crash between the two lines then refuses rollback, never allows it):
    echo "LIFT=$(date -u +%FT%TZ)" >> $W/state.env; PG -d gbrain -c "select t85_fence_off()"
    READBACK (as v3.1): 170; 0|170|27|f; health ok. From here cutover.sh and rollback.sh both refuse.
17. Post-cutover check (as v3.1; G060 with DB=gbrain).

18. First nightly, then close.
    bash $V32/nightly-first.sh
      ARMED must still be absent; runs `gbrainjob run nightly-sync` disarmed; requires rc 0 and a FRESH receipt
      (result ok, started after this run began); reconciles every queued file: per root "queued N paged P
      paged_unchanged U missing 0" and RECONCILE=ok; only then touches ARMED. Any failure: the cron stays disarmed,
      fix forward and re-run.
    PG -d gbrain -f - < $V32/74-fence-drop.sql   READBACK as v3.1 (fence objects 0; roles unchanged).
    Resume the two hermes crons to their pre-window state (VCRON_* in the receipt; hermes cron resume <id> for
    each that was scheduled).
    ssh nas-fleet 'cd ~/gbrain-standby/deploy/stack && ./gbrainctl standby status --host nas-fleet' -> FRESH ELIGIBLE=yes
    bash $V32/preflight.sh release  -> FREEZE=released on both hosts. Swaps are allowed again from here.
AFTER (owner)
19. Origin twins (as v3.1, unchanged: not moved).
20. Day 7 (as v3.1).

ROLLBACK (any time before step 16; from any of the points after 11, 12, 13, 14, 15, or a half-done one)
  bash $V32/rollback.sh       (re-run it after any interruption; it reads where it is)
  It refuses after the lift (LIFT in the receipt, or green serving as gbrain unfenced). Otherwise, skipping what is
  already true: stops the Studio's server and cron; renames back in ONE transaction (blue's OID -> gbrain, open;
  green's OID -> gbrain_v060, closed); STACK -> OLD_SHA and render; checks gbrain = 147 and the fingerprint = BLUE_FP;
  fence off + 74-fence-drop.sql on blue; up_guarded (blue's OID + 147 + OLD; postgres untouched); ARMED and both
  hermes crons back to EXACTLY the recorded pre-window state; records ROLLBACK_LSN; on nas-fleet, if step 15 moved
  them, canonical checkout back to NAS_OLD_SHA and containers repinned to OLD; waits for the standby to replay past
  ROLLBACK_LSN, same databases/OIDs on both hosts, nas server/cron revision OLD, `standby status --host nas-fleet`;
  then releases the freeze on both hosts.
  READBACK after it (as v3.1): v0.48 search rows; a v0.48 put + delete rc 0. Green (gbrain_v060, closed) is dropped
  once the cause is understood.
  After step 16: no rollback. Fix forward on green. Blue is reference only.

Files in t85/v3.2
  Operator scripts: preflight.sh, embed-launch.sh (+ embed-preflight.ts), shared-skills-off.sh (+ db-assert.ts),
  cutover.sh, rollback.sh, nightly-first.sh
  (+ nightly-reconcile.py), schema-replay-check.sh, swap-freeze.py, w-lib.sh (sourced by all), 50-fence.sql,
  74-fence-drop.sql, 73-schema-cleanup.sql and the v3.1 step-6/8/9 forms (30-green.sh, 31-green-index.sh, 41-, 70-72).
  Rehearsal only (ace-media): r-*.sh, sim/gbrainctl, lib.sh, 00-02, 51/59/61-64, 52-embed-endpoint.ts (the mock).
  Removed from v3.1's set: 80-rename.sh (its separate commits are the half-done states fix 2 removes; superseded by
  w-lib.sh rename_to) and the harnesses built on it (57-standby-drill.sh, 90-e2e.sh, 91-seg.sh, 92-r1-delete-redo.sh;
  they stay in t85/v3.1 with their evidence).
