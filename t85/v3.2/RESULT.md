RESULT, RUNBOOK v3.2 (card t_d6ce2b68). Per fix: what changed, and the rehearsal evidence (t85/v3.2/evidence).
Rehearsed on ace-media scratch (/srv/ci/scratch/t_d6ce2b68), 2026-12-03 00:57 to 01:31 PT. No live write, no metered
call: every embed request went to the loopback mock (52-embed-endpoint.ts MODE=mock); no key file existed anywhere in
the rehearsal. Live reads only (Studio, read-only): the 0b grep, the STACK sha, the hermes cron states, ARMED, the
gbrain* OIDs.

Rehearsal bed
  blue   the existing pre-upgrade dump (/srv/ci/scratch/t_85e7b5f0/dump/gbrain-live.dump, untouched) restored as
         `gbrain` in an isolated pg16 (live image digest, --network none): 613 s, 0 pg_restore errors, schema 147,
         50,960 pages, 1,029,117 vectors, 24 GB (evidence/restore.out). BLUE_FP = 50960 bedb58c865de4fe02f29ebc368edb3eb
         (the read's census).
  green  a v0.60 (1e104270) fresh init, schema 344, 60 synthetic pages / 300 chunks put by v0.60's own CLI with no key
         (r-green-fixture.sh). Not a rebuilt green: steps 6 to 10 are unchanged from v3.1 and keep its evidence.
  standby a REAL physical pg16 replica of that whole cluster (pg_basebackup -X stream with a slot, 19 s, streaming).
  sim    what cannot exist on ace-media is files driven by sim/gbrainctl: the Studio's and nas-fleet's compose
         containers (state + revision label), ARMED, the two hermes cron states. Postgres, the standby, OIDs,
         renames, WAL/LSNs, the fence, the git checkouts and pins (STACK, nas canonical, nas build checkout with
         t85-pin) and the swap freeze (real flock) are real.

FIX 1  Step 7 = embed-launch.sh (+ embed-preflight.ts)
  Changed: one launcher. start = settle earlier runs into the ledger -> refuse under $1 left -> keyless preflight
  container -> remove the previous stopped container -> one detached run `embed --stale --catch-up --max-usd <left>`
  whose shell repeats the preflight BEFORE it exports the key. The ledger charges each run from its OWN budget audit
  (GBRAIN_AUDIT_DIR per run: BudgetTracker's reserve/record/release lines, src/core/budget/budget-tracker.ts):
  record actual_cost_usd + every reservation never settled (in flight at a stop, charged at its held ceiling), or the
  run's reported spent_usd, whichever is larger. The preflight asserts current_database() + its OID + schema 344, that
  GBRAIN_DATABASE_URL is the only database source (DATABASE_URL unset, config.json names none, gbrain's own
  loadConfig() ends at it), and that the OpenAI base URL gbrain's own resolution (buildGatewayConfig +
  resolveNativeBaseUrl, the same code the embed uses) gives is api.openai.com, with no DB-plane base URL row.
  G060 also sets GBRAIN_DATABASE_URL and unsets DATABASE_URL.
  Evidence (evidence/r-embed-tests.out, evidence/embed/*; dollar figures at gbrain's $0.13/M tokens, CAP and the $1
  floor scaled to the fixture):
    T0  live expectation, clean config: "openai_base_url=https://api.openai.com/v1 ... PREFLIGHT=ok" (no key, no call)
    T1  receipt GREEN_OID = blue's: "PREFLIGHT=refused database gbrain_v060 has oid 2780557, expected 16384";
        nothing started, 0 mock calls
    T2  EMBED_DB=gbrain: "PREFLIGHT=refused database gbrain has oid 16384, expected 2780557"; nothing started
    T3  OPENAI_BASE_URL elsewhere: "refused the OpenAI endpoint resolves to http://127.0.0.1:8091/v1"; T3b no base URL
        while the mock is expected: "resolves to https://api.openai.com/v1" refused; T3c live expectation with
        config.json provider_base_urls.openai planted: "resolves to http://198.51.100.7/v1" refused; 0 mock calls
        across T1..T3
    T4  stop and resume (CAP 0.06): run 1 SIGTERM after 12 s with 100/300 chunks: exit 143, charged $0.0237705 =
        20 records $0.00833 + 10 in-flight reservations $0.01544; run 2 started with max_usd 0.03623 (= CAP - run 1),
        the stopped container removed first, its log kept (2 run dirs, 2 container.log); run 2 embedded the other 200,
        exit 0, $0.01667. Ledger total $0.040445 <= 0.06; mock billed $0.02917 (the ledger never undercounts);
        stale dry-run would_embed 0.
    T5  cap reached mid-run (CAP 0.027, above gbrain's up-front estimate $0.0265, below the real cost): run 1 rc 11
        cost_cap with 265/300, charged $0.02672; resume got max_usd 0.000284 and gbrain itself refused it up front
        (cost_cap_exceeded: estimate above what is left), $0; next start: "authorization exhausted: charged
        $0.026716 of $0.027 ... ask the owner". Total charged $0.02672 <= CAP; mock billed $0.02333 <= CAP.
    T5c control, v3.1's recipe (bare CLI, same --max-usd 0.027 twice): run 1 rc 11, run 2 rc 0 with a fresh full cap;
        billed $0.02625 on this fixture (under the cap here only because run 1 stopped early; the read measured 18%
        over on its fixture). The launcher would have given run 2 at most what was left.
  Found: v0.60 refuses a run whose up-front estimate exceeds its cap ("estimated at $0.0265, above the $0.01 cap;
  nothing ran"). With ~$84.73 estimated, the first live run starts under $100; a resume after a cost-cap stop will
  usually be refused by gbrain itself, which the runbook treats as STOP (owner decides).
  Not re-run here: the --catch-up A/B (the read reproduced rc 11 time_budget without it and rc 0 with it); the
  launcher passes --catch-up on every run.

FIX 2  cutover.sh / rollback.sh, state-aware; the rename in one transaction; up_guarded
  Changed: both scripts begin with wstate (databases by OID with names, flags, versions, fences; server/cron state and
  revision; ARMED; STACK sha and pin; hermes crons; nas canonical sha and containers; freeze on both hosts) and skip
  what is already true. rename_to: close both, end their sessions, rename (the one holding `gbrain` first), open the
  target side, all in ONE transaction; if the session ends early it re-reads: target reached = done (ended after
  COMMIT), else rolled back, re-run. Refuses a third database on a target name. up_guarded: STACK's pin decides the
  expected database (M -> green OID + 344, OLD -> blue OID + 147), --no-deps with every service but postgres,
  gbrain-pg StartedAt compared. rollback.sh refuses after the lift (LIFT receipt, or green serving unfenced).
  Evidence (evidence/r-rollback.out, evidence/cutover/window.log + state.env): 11 independent VERIFY readbacks after
  rollbacks, 11 PASS, 0 FAIL. Each checks: blue OID = gbrain open, 147, fingerprint = BLUE_FP over 50,960 pages,
  fence objects 0; green OID = gbrain_v060 closed; STACK and nas canonical at OLD; Studio server+cron running OLD;
  nas server+cron OLD; ARMED restored; crons restored EXACTLY (pre-window was deliberately one scheduled, one paused:
  "scheduled,paused" every time); the real standby replayed past ROLLBACK_LSN; freeze released on both.
    Rollback points (one round each): after 11 (nothing renamed: v3.1's recipe refused here), 12, 13, 14, 15. After
    15: "15: nas-fleet canonical 1421c5e12e17 -> P f65fddfc0ee6", "REPIN=ok", replay past RENAME_LSN, databases equal
    on both; rollback: "nas-fleet canonical f65fddfc0ee6 -> NAS_OLD 1421c5e12e17", repin to OLD, "standby replayed
    past ROLLBACK_LSN 5/390EF8E0". PASS.
    Forward rename interrupted after each of statements 1..7 (a real connection loss: the session terminates itself):
    rc 3, databases unchanged ("16384:gbrain:true 2780557:gbrain_v060:true") every time; after statement 8 (COMMIT):
    rc 0, recognised as done, cutover continued. Rollback's rename interrupted after 1..7: unchanged
    ("gbrain_v048:false / gbrain:true"); after 8: done; re-run PASS.
    Half-done states an older recipe leaves: both closed after the closes -> cutover finished the rename; renamed but
    both closed -> cutover reopened green. Each rolled back, PASS.
    up gate: STACK at P while gbrain is blue: "REFUSED: up: revision 1e104270aaaa expects gbrain = oid/schema 2780557
    344, found 16384 147"; STACK at OLD while gbrain is green: "expects ... 16384 147, found 2780557 344"; containers
    unchanged by both refusals.
    After the lift: green fence off -> "REFUSED: green serves as gbrain UNFENCED (0|170|27|f): past the lift"; with
    LIFT recorded -> rollback and cutover both refuse.
    R1 closing readback on blue with today's v0.48 build (evidence/r-r1-readback.out): 147, fence objects 0, search 5
    rows, put rc 0, delete rc 0, probe gone.
  Not shown: the real gbrainctl/compose on the Studio (sim stand-in; the read ran the real gbrainctl with fake Docker:
  render, guarded stop, up). The scripts were syntax-checked with the Studio's own /bin/bash 3.2.57 (all seven ok) and
  ran under bash 5 on ace-media.

FIX 3  Standby: canonical pin, --host, the window-long freeze
  Changed: step 0c builds P on nas-fleet from a BUILD checkout (~/gbrain-standby-next, branch t85-pin = P); step 15
  moves the CANONICAL checkout (~/gbrain-standby) to P from it, then repins; rollback moves it back to NAS_OLD_SHA and
  repins to OLD. Every standby status call carries --host nas-fleet. swap-freeze.py holds the swap lock on both
  hosts from step 1 to 18 (or the end of rollback); every window script refuses while either holder is gone.
  Evidence: evidence/standby-status-nohost.out: gbrainctl @ d5ff3551 (both canonical checkouts today) `standby status`
  without --host: "--host <name> (or --host-file) is required", rc=64. evidence/swap-freeze.out: with the freeze held,
  the live tooling's own swap lock (gbrain_swap.lock() @ d5ff3551) raises "Refused - another gbrainctl swap command
  holds .../.lock"; after release it is taken; a second hold is idempotent. Rollback rounds above: the freeze was held
  on both (sim) hosts through each window and released only after the standby readback.

FIX 4  First nightly while disarmed: nightly-first.sh + nightly-reconcile.py
  Changed: ARMED must be absent; `gbrainjob run nightly-sync`; rc 0; a fresh ok receipt (started after this run
  began); reconcile per root: every importable file newer than QUEUE_SINCE (the cron's stamp read at 0g) must be a
  live page by source_path relative to its root, lowercased + NFC (the import's own readback rule); missing 0 for
  every root; only then ARMED.
  Evidence (evidence/r-nightly-reconcile.out): a real v0.60 `import <root> --no-embed` of two synthetic roots, files
  queued after a stamp, older files and a dot file not queued: "root vault: queued 4 paged 4 ... missing 0", "root
  entities: queued 1 paged 1 missing 0", RECONCILE=ok rc 0 (W-Upper.md matched case-insensitively); then one file
  written after the import: "root vault: queued 5 paged 4 ... missing 1 e.g. notes/late.md", RECONCILE=MISSING rc 1.
  Not rehearsed here: gbrainjob itself and the receipt check (no cron image on ace-media); the read ran the real v0.60
  gbrainjob disarmed (rc 0, roots_imported=1) and showed the armed-first race.

FIX 5  Preflight additions
  0b gate: preflight.sh check0b; rehearsed: a printer without fused_score -> rc 2 BLOCKED; both present -> STEP0B=ok.
    LIVE read 2026-12-03 ~01:00 PT: grep -c fused_score ~/gbrain/rail_render.py = 0, ~/.hermes/scripts/grounding.sh
    = 0. THE WINDOW IS BLOCKED TODAY until both lines land.
  Cron states: preflight.sh record writes VCRON_<id> and ARMED_PRE; rollback restores exactly (rehearsed above with
    a mixed scheduled/paused pre-state). LIVE read today: both crons enabled, state=scheduled; ARMED present.
  Restore keeps the old HNSW (unchanged from v3.1's step 5).
  6c fail-closed: schema-replay-check.sh (evidence/schema-replay-check.out): t85/schema-145-to-344.log and the v3.1 migrate log ->
    6c=ok with the one accepted deferral; the item-4 log ("canceling statement due to statement timeout") -> STOP;
    an rc 1 -> STOP; the v3 clone's log -> STOP on "[shared-skills] action_required" unless the operator accepts it
    before booking (RUNBOOK 0h, ACCEPT_6C).
  Steps 5 to 8: a written rule (nothing else large on gbrain-pg; docker stats between steps), not a mechanism.
  Step 8 sets statement_timeout/lock_timeout to 0 and shows them in the same session; no IF NOT EXISTS.

Not taken (operator ruling): production-shaped Compose/promotion rehearsal on the exact release images; a WAL-slot
sizing study; moving the origin-twins repair. The window is booked at 6.5 h.

Open before booking
  - Step 0b lines absent on the Studio (read above): blocks the window.
  - M and P do not exist yet (PR #20 open); the rehearsal used a stand-in M and a synthetic P.
  - 0h: rule on the "[shared-skills] action_required" line. The facts for the ruling are in section 0h below
    (card t_c36de475). No ACCEPT_6C default was added.

Cleanup (evidence/cleanup.out, r-cleanup.sh): ace-media containers_left 0, freeze_holders_left 0, scratch dir
/srv/ci/scratch/t_d6ce2b68 absent; the pre-upgrade dump untouched: 9086039174 bytes, mtime 1796229116 (as the read
left it). No live deviations.


================================================================================================================
v3.2 delta, card t_c36de475 (operator delta read at 9b4f131d). ace-media scratch /srv/ci/scratch/t_c36de475,
2026-12-03 01:45 to 02:07 PT. Mock embedder only, 0 metered calls, no live write. Evidence: evidence/c36/.

ITEM 1  Spend-ledger hole in embed-launch.sh
  The hole: `start` ran `docker run -d` and wrote meta.json after it; settle_all skipped a run dir with no meta.json.
  A launcher that died between those two lines left a run that spent but was never charged, and the next `start`
  handed out the full remainder again.
  Changed (embed-launch.sh):
    - meta.json is written BEFORE the container starts (container_name = NAME, container_id ""), atomically
      (tmp + rename); the id is filled in after `docker run`. The container carries the label t85.embed.run=<run>.
    - settle_one charges any run dir with meta.json OR an audit directory. With no container id recorded it finds
      the container by its run label; with no container at all (removed by hand, or never started) it charges from
      the audit alone (exit "gone"). A run dir with neither meta.json nor an audit dir, or an unreadable meta.json,
      returns 4.
    - settle_all walks EVERY run dir (nothing is skipped). `start` refuses on rc 2 (a run still in progress) and on
      any other settle failure ("settle could not account for every run dir: nothing started").
    - Test hook, rehearsal only: T85_REHEARSAL=1 T85_DIE_AFTER_RUN=1 makes the launcher SIGKILL itself right after
      `docker run` returns (before the id write; in the old code, before the meta write).
  Test: r-embed-ledger-hole.sh (fixture green of 40 synthetic pages, loopback mock, CAP 0.06)
    L1  launcher killed after the container start; the run finishes and bills the mock; then `start`
    L2  run dir with an audit directory and no meta.json -> charged from the audit
    L3  run dir with neither -> `start` refuses, nothing started
  Failing first (evidence/c36/hole-before.out, the old launcher + the hook only, commit c6f5299a):
    L1 "meta.json ABSENT"; the killed run billed $0.01666821 (40 mock calls); the next start got --max-usd 0.060000:
       "FAIL L1 killed run charged $0.00000000 (mock billed $0.01666821); --max-usd 0.060000 (want ... 0.043332)"
    L2 FAIL (charged 0, --max-usd 0.060000), L3 FAIL (start rc 0, a container started). RESULT FAIL.
  With the fix (evidence/c36/hole-after.out):
    L1 "SETTLED {"charged_usd": 0.01666821, "container_id": "85320db65687", "exit": "0", ...}" found by label;
       "PASS L1 killed run charged $0.01666821 >= mock billed $0.01666821; --max-usd 0.043332 = CAP - charged"
    L2 "PASS L2 audit-only run charged $0.005 (record 0.003 + open reservation 0.002); --max-usd 0.055000"
    L3 "settle: cannot account for run dir 20990101T000001Z (no meta.json, no audit directory)" ->
       "REFUSED: settle could not account for every run dir (see above): nothing started"; "PASS L3 start refused
       (rc 3), nothing started". RESULT PASS.
  revert-fails: yes -- r-embed-ledger-hole.sh L1/L2/L3 failed with the fix reverted (hole-before.out, c6f5299a).
  Regression: r-embed-tests.sh re-run on the fixed launcher (evidence/c36/r-embed-tests.out, fresh 60-page fixture):
    T0..T3d refusals unchanged, 0 mock calls; T4 stop/resume ledger $0.040445 <= 0.06 (mock billed $0.02917);
    T5 cap mid-run: ledger $0.02559 <= 0.027, then "authorization exhausted ... ask the owner". T5c (the bare CLI
    control, not the launcher) billed $0.02500 under 0.027 on this fixture, unlike the earlier run; it tests v3.1's
    recipe, not this launcher.
  bash 3.2: `/bin/bash -n` on the Studio (GNU bash 3.2.57) -> syntax ok. Ran under bash 5 on ace-media.

0h  The fact for the shared-skills ruling ("[shared-skills] action_required" in 6c)
  Bed: the pre-upgrade dump restored as gbrain_0h in an isolated pg16 (647 s, 0 errors, schema 147, 50,960 pages,
  1,029,117 vectors), version 147 -> 145, v0.60 (1e104270, installed 0.60.785.0) apply-migrations --yes --mode off
  --no-autopilot-install: rc 0 in 336 s, schema 344 (the v3 clone's state; no fence, no drain, no embed). The same
  two lines as the v3 log (evidence/c36/r-0h-clone.out):
    [shared-skills] action_required. 1 source(s) need host action; no grants or bundle consent changed. ...
    [shared-skills] default: db_only_export_required: preview gbrain apply-migrations --migration 0.53.0
      --export-db-only --content-root <new-root> --export-source default --dry-run --json; approve quiescence and
      backup choice before exporting. Memory stays available.
  `gbrain apply-migrations --migration 0.53.0 --dry-run --json`: rc 0 (evidence/c36/0530-dryrun.json).

  Which source: `default`, the brain's only source (50,960 live pages). Its stage `inventory` is action_required with
  root null: sources.local_path is NULL and there is no sync.repo_path config row, so the migration has no canonical
  directory for it (migration.ts: no root and policy mode `content` -> db_only_export_required). This is the dump's
  database state, not an ace-media path artefact: the check reads the DB, not the filesystem. publication:
  consent_required. --list shows 0.53.0 as applied_pending_host_work; doctor warns minions_migration
  (migration_host_work_pending).

  What the action is: a database-only export. `--export-db-only --content-root <absent dir> --export-source default`
  writes every active page of the source as Markdown into a NEW directory, then BINDS the source to it (a managed-
  source claim: the directory becomes the source's canonical root), turns on shared-skill persistence if it is off
  (persistence_brain.skill_bundles_enabled is false on this brain) and adds gbrain's packaged shared skills to it. It
  needs --confirm-quiesced (all writers stopped, no cycle lock or open persistence request) and --backup-confirmed or
  --acknowledge-no-backup. The database is retained ("database_retained": true).
  It CANNOT run on this brain as it stands: the preview refuses (evidence/c36/export-preview2.json, rc 1):
    "The v0.53.0 preview could not be computed: This migration is bounded to 5,000 active pages per source; split
     or use a reviewed bulk export."  (migration-export.ts:84, `pages.length > 5000`; error code export_limit)
  default has 50,960 active pages. So the named host action has no runnable form here short of splitting the source.

  If it is never done (measured on the 344 clone with the host work open; evidence/c36/r-0h-effects*.out):
    - search: works. A page imported after the migration was found (`search zzt85probe2` -> 1 row). The host-work
      state is read only by apply-migrations, doctor and the opt-out command (migration-host-work.ts consumers:
      apply-migrations.ts, doctor/checks/local-runtime.ts, migrations/opt-out.ts); no search, import or sync path reads
      it. (Two common-word keyword searches returned 0 rows on this clone while their tsvector matches are 3,123 and
      3,931 pages. gbrain labels that result "degraded: embed_unavailable, keyword_zero, projection_pending": no key in
      the rehearsal, and the clone skipped 6e's projection drain. After the opt-out below it is the same, 0 rows with
      the same three labels (evidence/c36/search-after-optout.out), so it is not 0.53.0.)
    - import: works. `import <root> --no-embed` (what the nightly runs per root) into source default: rc 0, pages
      50,960 -> 50,963, 3 chunks.
    - nightly sync: it is that import per root, so it runs. Not run here: gbrainjob itself (no cron image on
      ace-media), as in v3.2.
    - what does change: doctor stays at "warnings" (minions_migration warn, code migration_host_work_pending) until
      the work is done or the source opts out; `apply-migrations --list` shows applied_pending_host_work instead of
      applied; every apply-migrations / post-upgrade run prints the two lines again, so 6c and every later upgrade's
      schema-replay-check stops on them unless accepted; per the v0.60.754.0 notice, `gbrain serve` names it once at
      startup (not run here), and ordinary commands print nothing about it (same notice; not measured here).
  Does doing it write outside the database: yes. The export writes the Markdown of every page (private pages too)
  into the new --content-root directory and a sibling staging directory (mode 0700), refuses a destination inside a
  Git worktree, takes a lock file under GBRAIN_HOME/persistence/locks, binds the source to that directory (from then
  on it is the source's canonical files) and adds the packaged shared skills there. Only its --dry-run writes
  nothing (the shared_skills/sync config checksum was unchanged across the preview).

  The other way the code itself names (doctor's message, migration-host-work.ts): opt the source out. Probed on the
  CLONE only (r-0h-effects2.sh D): `gbrain sources shared-skills default off` -> "Shared skills off for source
  default." It is ONE database write (UPDATE sources SET config = config || {"shared_skills": false}; the config
  table checksum was unchanged, the sources row changed; source-opt-out.ts writes no file). Then `apply-migrations
  --yes`: rc 0, "[shared-skills] No source needs host action ... default (no host action owed):
  source_shared_skills_disabled ..."; schema-replay-check.sh on that log WITHOUT ACCEPT_6C -> 6c=ok; --list 0.53.0
  -> applied; doctor no longer warns on it; search still finds the probe. Reversible with `... default on`.
  Whether to accept the line, opt the source out (on green, before 6c), or split the source is the operator's
  ruling; nothing here sets a default.

----------------------------------------------------------------------------------------------------------------------
v3.2 delta, card t_6c89c371: the 0h ruling as step 6c. Operator ruling (on t_c36de475's 0h report): opt the default
source OUT of shared skills on green; no ACCEPT_6C for that line, no source split. ace-media scratch
/srv/ci/scratch/t_6c89c371, 2026-12-03 02:13 to 02:54 PT. No key, no metered call, no live write; --network none
postgres. Evidence: evidence/6c-optout/ (r-6c-long.out, r-6c-short.out, both runs' apply-migrations logs, restore.out).

6c-optout  Rehearsal: r-6c-optout.sh on a clone at schema 147 of the dump
  Bed: the dump restored once as gbrain_base (0 pg_restore errors; 147, 50,960 pages, 1,029,117 vectors, 24 GB; 1385 s),
  then each order on gbrain_v060 = a fresh `create database ... template gbrain_base`; GREEN_OID by preflight.sh green.
  Every gbrain call of 6c and 14 runs with one GBRAIN_HOME (window/gh060), as G060 now mounts it.

  long (the RUNBOOK order), GREEN_OID 2785859:
    6b 147 -> 145
    log 1  apply-migrations rc=0, 588 lines, version 344; line 245 "pages_live_origin_key deferred: ... 29
           duplicate-origin group(s)"; lines 582/583 "[shared-skills] action_required. 1 source(s) need host action"
           and "default: db_only_export_required ..."
           schema-replay-check (no ACCEPT_6C) -> "6c=STOP schema replay reported:" + ONE line, the action_required one
    refusal  receipt GREEN_OID=1 -> "DBASSERT=refused database gbrain_v060 has oid 2785859, expected 1", REFUSED,
           rc 3; default shared_skills still unset (nothing written)
    opt-out  shared-skills-off.sh off -> "database current_database=gbrain_v060 oid=2785859 version=344", DBASSERT=ok,
           "Shared skills off for source default.", status configured false / preserve_files /
           source_shared_skills_disabled, receipt SHARED_SKILLS_DEFAULT=off, "SHARED_SKILLS=off source=default
           configured=false"
    log 2  apply-migrations rc=0, 7 lines, version 344: "[shared-skills] No source needs host action ..." and
           "default (no host action owed): source_shared_skills_disabled ..."
           schema-replay-check (no ACCEPT_6C) -> 6c=ok, check rc 0
    step 14 readbacks (G060 form, the 6c home):
           apply-migrations --list -> "applied  0.53.0" (every migration applied; "All migrations up to date.")
           doctor --json -> checks with code migration_host_work_pending: none
    undo   shared-skills-off.sh on -> SHARED_SKILLS=on configured=null (key deleted); off again -> configured=false
  Contrast, a FRESH empty home on the same green: --list shows 0.53.0 (and every host migration) "pending": the
  ledger --list reads is GBRAIN_HOME/migrations/completed.jsonl, not the database. v3.1's G060 used a throwaway
  /tmp/gh, so step 14's --list readback could only pass with the home 6c ran in. G060 and shared-skills-off.sh now
  mount $W/gh060 (made at 0f). A bare `grep -c migration_host_work_pending` on doctor --json is 1 even when clean (the
  behavior_changes disclosure names it), so the step-14 readback filters by check code; t_c36de475 A2 shows the same
  filter catching the warning before the opt-out (minions_migration warn migration_host_work_pending).

  short (the opt-out before the first apply-migrations), GREEN_OID 2780583: NOT taken.
    shared-skills-off.sh off on the restored 145 schema: DBASSERT=ok at version 145, then the gbrain CLI itself ran
    "Schema version 145 -> 344 (199 migration(s) pending)" at connect, inside the opt-out's output, including
    "pages_live_origin_key deferred ..."; then the opt-out wrote (configured false), version_after 344.
    The one apply-migrations after it: rc 0, "[shared-skills] No source needs host action", check -> 6c=ok, but
    without the "6c: accepted: pages_live_origin_key" line: the schema replay's lines were never in 6c.log, so the
    fail-closed check could not have seen a replay error. The order stays long.

  Cleanup: see the handback (containers and scratch removed after evidence was copied).
