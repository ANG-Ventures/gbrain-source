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
  - 0h: rule on the "[shared-skills] action_required" line.

Cleanup (evidence/cleanup.out, r-cleanup.sh): ace-media containers_left 0, freeze_holders_left 0, scratch dir
/srv/ci/scratch/t_d6ce2b68 absent; the pre-upgrade dump untouched: 9086039174 bytes, mtime 1796229116 (as the read
left it). No live deviations.
