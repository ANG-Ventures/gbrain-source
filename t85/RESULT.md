t_85e7b5f0 gbrain fork -> upstream parity: result (daedalus-opus, ace-media, 2026-12-02)

VERDICT: the code merge is done (draft PR #20). Do NOT run it in place on the live brain yet. Measured on a copy of
live, the upgrade turns off search for every page until a rebuild finishes (~18 min here). That rebuild also
throws away the vectors on 98% of chunks whose text did not change. Re-embedding them costs about $85 and takes
hours. The fix to try first: stamp the provenance hash on the old vectors before the rebuild (script below; its
proof run was still going when this run ended). A blue/green database is the safer cutover. The schema itself is
fine: it migrated cleanly in 150 s, and the standby replays it.

1. PR
   ANG-Ventures/gbrain-source#20 (draft), branch daedalus-opus/t_85e7b5f0-parity-0.60.785, head e383ccf5:
     b1ebf55f  merge upstream stable-v0.60.785.0 (e382f7eb) into master 808372ca (2-parent; land with --method merge)
     41d33baf  deploy: server image on bun 1.4.4; DATABASE_URL names sslmode (default disable)
     1ccc88c0  ci: map ubicloud-standard-* runner labels to GitHub-hosted runners
     e383ccf5  follow-up: verify reds (stale doc path, module/function-size, serial-files row)
   The pull_request event fired NO workflow on this PR (0 runs, the PR shows commits=10000 (the API cap), 16,227 files).
   CI was dispatched by hand instead.
   Run 46933046112 at 1ccc88c0: 77 ok / 19 failed. e383ccf5 fixes 4 of those reds (verify: docs path, module-size,
   function-size; serial-files). The other reds fall into 3 groups:
     (a) runner-label structural tests (4 files). They assert ubicloud labels, which my CI mapping commit changes.
     (b) dependency-audit. The bun.lock is upstream's byte for byte.
     (c) 8 persistence-validation Postgres arms (access/member tests), 1 serial timeout, brainbench.
   Not proven own vs inherited yet. Baseline run 46934635993 = pure v0.60.785.0 plus the same runner mapping, on the
   same runners, branch daedalus-opus/t_85e7b5f0-baseline-0.60.785. Compare its failed-job set before
   calling any red the merge's. Local, under bun 1.4.4: tsc clean; the fork canaries below pass.

2. Census: 44 fork commits not upstream (proved by content: added-line presence in upstream + targeted reads)
   STILL NEEDED, re-applied:
     25e58824 per-caller rerank budget + 2000-char lexical cap (live: search.caller_budget_ms rail-prod/rail-cli 12000)
       -> ported to hybrid/rank.ts, hybrid/arms.ts, ops/search.ts, caller-budget.ts. Canary
          test/search-caller-budget.serial.test.ts 15/15. Reverting rank.ts makes 4 fail.
     9bd1cfeb getAllConfig 10 s TTL cache -> layered under upstream's request-scoped snapshot. Canary 7/7.
          Reverting the cache makes 1 fail.
     44f1763d gpt-6.1-terra price row (upstream has none) -> kept; model-pricing 35/35
     deploy/ (d88a1575 7969d968 e736c525 c9673aa4 e02d91ea b8521333 44dbdb5b d5ff3551 febb1b8e be24c3b8) -> untouched
          by the merge; deploy/stack tests 87 + 65 pass, 1 skip
     7bcdf8a3 config/ gate lists -> kept
   ABSORBED upstream (theirs taken):
     4a419262 fable-5-1 registry (upstream: 1M ctx, 64K judge cap, 10/50 with 0.025x cache read)
     bbe506bf 2842fedc 08b8450f 1af5ae67 1345fd6c: opus-5-5, sonnet-5-5, haiku-5-5 (tiered), gpt-6.1-sol, gpt-6.2-sol/astra rows
     b0a383c1 "astra never a tier": upstream "tier discovery ignores the astra suffix"; openai-latest canary 30/30
     e69ac513 4aa94cb3 2d3fd762: page_versions.title + revert re-projection (upstream page-state schema + submitPageMutation)
     7b6ae983 43f45e4f canonical push-lock key (upstream realpath key; canary workspace-push-lock-key 2/2)
     dc9a8106 a84a9fea isolation-lint R5 (upstream has its own R5)
     7eaa163c a445f6fb 5deb54c6 heavy-tests/door pins (upstream pins are newer)
     89a5caea 00332c65 e2e flake fixes (upstream rewrote the test; fork barrier API gone)
   OBSOLETE, dropped:
     b8746ca7 d495b909 ff0e93f8(zembed half): live DB has no embedding_zembed column, no zembed_embedding_jobs table
     9487e68f 964d924f 2a954740 c7851e57 rerank-health paging: notify.py is absent in gbrain-server-1 since the 11-23
       container cutover (checked: /gbrain/.hermes/scripts/notify.py missing); gbrain-stack-watch pages the fallback
     4a419262 seams GBRAIN_ANTHROPIC_EFFORT, GBRAIN_BRAINSTORM_MODEL: set nowhere (stack .env, compose, hermes-home)
     37fe2d04 title-precedence reconcile: one-time 0.42->0.48 hash fix
     fork schema migrations v146/v147: upstream owns those numbers (see 3a)
   PARTIAL: 5c552be2 808372ca stage timing. Upstream now times the stages itself (stage-timings.ts) and returns
     _meta.retrieval.timings on every search. Persisting that into mcp_request_log.stage_timing is NOT carried. The column
     stays and holds pre-upgrade rows only. No hermes-home consumer reads it.

3. Breaking-change list v0.48.2.0 -> v0.60.785.0 (target)
   3a schema: config.version 147 -> 344 = 199 migrations (v146..v344; list: migrations-146-344.tsv). None has a down
      path; rollback = restore the pre-upgrade dump. FORK COLLISION: live config.version=147 holds the fork's
      v146 (page_versions.title) and v147 (mcp_request_log.stage_timing). Upstream v146 (extract_atoms
      transcript state) and v147 (oauth_client_capability_grants) would be SKIPPED (runner pends version > current).
      Fix: UPDATE config SET value='145' WHERE key='version' before migrating; the fork DDL is idempotent and stays.
      Data-touching: v153 queues ALL pages for a text-projection rebuild; v232 rebuilds CJK FTS (43 s);
      v171 adds embedding_input_hash with no backfill (this is the vector loss, see 5).
      Deferred by the migration: pages_live_origin_key (29 duplicate-origin groups in source default;
      preview: gbrain repair origin-twins --source default).
   3b runtime/config:
      - TLS: a non-local Postgres host now needs sslmode in the URL (error postgres_tls_required). The stack
        reaches `postgres` over the compose network -> entrypoint appends sslmode=disable (in PR).
      - bun >= 1.4.4 (package.json engines) -> server image bumped (in PR).
      - serve no longer migrates; writes are refused migrations_pending until `apply-migrations --yes` (or
        `init --migrate-only`) has run -> explicit step in the runbook.
      - apply-migrations --yes also authorizes the "Phase F autopilot install". Always pass
        --mode off --no-autopilot-install.
      - search score scale changed: new `score` ranged -7.4..18.5 on the A/B set (old 0.51..1.22). The mem0
        prefetch (hermes-agent plugins/memory/mem0/gbrain_recall.py) filters on score >= min_score, so check
        that threshold before the cutover. MCP shape unchanged: result.content[0].text is a JSON array of
        {slug, page_id, title, score, ...}, checked on the old build. The new build answered 0 rows on the
        un-drained copy.
      - postgres driver is vendored (#postgres -> vendor/postgres); new top dirs rust/ apple/ native/ vendor/ third-party/.
   3c fleet call sites: help shows no top-level command removed (old 78, new 112). Fleet forms all parse on the
      new build: serve --http/--port/--bind, import <dir>, extract <sub>, stats, search/query/think (MCP ops
      search{query,limit}, query{query,limit}, think{question}, traverse_graph still exist). PRE-EXISTING BUG:
      deploy/stack/cron/jobs/nightly-sync.sh runs `gbrain extract-links`, which is "Unknown command" on the
      CURRENT build too. That job has failed (non-fatally) every night. The form is `extract links --dir`.
   3d new background work / outbound: telemetry is off by default and ships no endpoint; we can set
      GBRAIN_TELEMETRY=off anyway. The mcp_request_log retention prune is opt-in
      (cycle.purge.mcp_request_log_retention_days), off by default. New provider hosts (exa, fireflies, particle,
      typesafe, mistral-eu, wakeshift) are contacted only when someone configures them. self_upgrade stays off.
   3e licence: MIT, LICENSE unchanged. vendor/ and third-party/ not audited file by file (follow-up).
   3f external-code audit: NOT run (skill external-code-ingest-audit not executed this run). dependency-audit job
      reports bun audit advisories on upstream's own lock (follow-up).

4. Target: stable-v0.60.785.0 (e382f7eb). It is on upstream's stable channel (GitHub non-prerelease plus the
   stable-v tag), published 2026-11-28 22:07Z, the newest stable at least 3 days old. Open issues naming 0.60.785,
   .787, .789 or .791: 0. v0.48.2.0 predates the stable channel (first stable v0.60.474.0, 10-28), so this upgrade
   path is outside upstream's tested upgrade promise.

5. Rehearsal (ace-media scratch, pgvector pg16 same digest as live; live copy = pg_dump -Fc over the Studio lane,
   read-only, 9.09 GB in 141 s; restore -j8 1256 s rc 0, empty stderr)
   before: schema 147, pages 50,960, chunks 1,029,117 (all embedded, 663.8M tokens), page_versions 22,575,
            mcp_request_log 108,355, query_cache 74,193, DB 25.7 GB (counts-before.tsv)
   schema 145 -> 344: 199 migrations, 150 s, EXIT 0 (slowest: v153 68 s, v232 43 s, v189 9 s)
   after schema: every table's row count is unchanged; 131 new tables; DB 26.1 GB (counts-after-schema.tsv)
   search right after the schema step: 0 rows for 20/20 real prefetch queries (all 50,960 pages queued, v153)
   projections drain (concurrency 4): 1,102 s, 50,960 rebuilt, 0 failed. upstream's own estimate said "about 5 min"
   after the drain: chunks 1,040,319, vectors 0. The rebuild nulls every legacy vector that has no
     embedding_input_hash. Only 69,250 of 1,029,117 old rows had even an embedded_text_hash.
     `embed --stale --dry-run`: would embed 1,034,601 chunks (~650M tokens; ~$85 at $0.13/M, hours).
   98.1% of new chunks (1,020,205 / 1,040,319) have text byte-identical to an old embedded chunk. Old and new use
     byte-identical title-prefix wrapping (buildContextualPrefix / wrapChunkForEmbedding diffed), and all 50,960 pages
     are contextual mode 'title'.
   retrieval A/B, 20 real recent prefetch queries (query_cache, read in scratch only), CLI search --limit 5 cold:
     old (copy B, v0.48): 20/20 non-empty, p50 5.9 s p95 7.3 s (includes bun start + rerank relay)
     new after drain (copy A, no vectors): 9/20 non-empty (all keyword-only); on those 9, top-5 page overlap 0.694,
       top1 same 6/9; p50 4.5 s p95 11.2 s. The 11 empty ones had strong old answers (rerank up to 12.3). This is
       the vector loss, not a ranking verdict. A fair A/B needs the vectors kept (mitigation below).
   old v0.48 code still READS the migrated v344 schema (keyword search returned rows), so the old server can keep
     serving during the drain.
   mitigation under test (unproven at hand-off): work/t85_stamp_legacy_vectors.ts. It stamps, using upstream's own
     embeddingInputHash(), the hash the v0.60 writer would record on each legacy vector, then the drain keeps the
     vector. Rehearsal copy E: /srv/ci/scratch/t_85e7b5f0/mitig/run.log on ace-media.

6. Standby (two scratch PG16: primary C = live copy, hot standby D via pg_basebackup -R -S slot, 37 s)
   physical streaming: DDL and data replay like any WAL; same PG major, so no rebuild is needed for the version
   change itself.
   WAL: migration 5.03 GB in 176 s; drain (concurrency 8, 945 s) 48.6 GB. The local replica kept up (max lag
   46.8 MB, final 0). After replay, D read schema 344 and 50,960 pages / 1,040,319 chunks, identical to C.
   RISK: live max_slot_wal_keep_size is 8 GB and the NAS link is ssh at about 100 MB/s. 54 GB of WAL at about
   51 MB/s is fine only while the link keeps up. Watch the slot: wal_status lost means `standby seed --reseed`
   (~10 min).
   swap tooling: SQL is PG-level plus `select count(*) from pages`, so it is version-agnostic. BUT the NAS's
   stopped server and cron images must be rebuilt at the new revision before the standby is ELIGIBLE: an old
   image on a 344 schema serves reads and has its writes refused. Upgrade order: primary DB, then both hosts'
   images, then re-enable the swap.
   Fast-rollback option: run pg_wal_replay_pause() on the NAS before the upgrade. That keeps a pre-upgrade copy,
   but the slot then holds all ~54 GB of WAL (> 8 GB cap, so the slot is invalidated). It works only for the
   blue/green path below.

7. Live upgrade runbook (Apollo). Recommended: BLUE/GREEN inside the live cluster.
   0. Pre: merge #20 (--method merge), pin PR for hosts/studio.toml at the merge sha, gbrainctl build on studio +
      nas-fleet. Pause hermes-home gbrain-stack-watch 70c54de14efe and gbrain-standby-watch dd1e1edb0001.
   1. Backup: gbrainjob run pg-backup (restic) + a local pg_dump -Fc (TCP path); note both receipts.
   2. Pause writers: touch-off cron ARMED (docker exec gbrain-cron-1 rm /state/ARMED), no nightly in window.
   3. Green DB: CREATE DATABASE gbrain_v060; pg_restore -j8 the step-1 dump into it (~20 min here; the old
      server keeps serving `gbrain`).
   4. On gbrain_v060, from a one-off container of the NEW image (DATABASE_URL ...?sslmode=disable):
      UPDATE config SET value='145' WHERE key='version';
      gbrain apply-migrations --yes --mode off --no-autopilot-install   (~150-180 s)
      bun t85_stamp_legacy_vectors.ts  (only after its proof run reads vectors kept)
      gbrain projections drain --concurrency 8   (~16-18 min)
      gbrain embed --stale --dry-run   -> expect ~20k chunks, then embed them (--max-usd ~3)
      gbrain doctor --only text_projection_readiness,schema_version
   5. Verify on green: 20-query A/B against blue (same harness, sec/ab), mem0 min_score check, MCP search shape.
   6. Cut over: point GBRAIN_PG_DB at gbrain_v060, gbrainctl up (~15 s). Re-arm cron and run nightly-sync once:
      the import is incremental and catches the window's brain-repo writes. OAuth clients re-register only if
      gbrain_v060 lacks a token minted in the window (rail-prod refetches).
   7. Standby: watch slot wal_status during 3-4. Reseed if it is lost. Rebuild the NAS images, then
      `standby status` must read FRESH ELIGIBLE.
   Rollback: until step 6 it is free (blue untouched). After step 6, flip GBRAIN_PG_DB back to gbrain (old
   images): window writes are lost, and the nightly re-import restores the corpus. Drop blue only after 7 days green.
   In-place alternative: steps 4-5 run on `gbrain` itself. Search is degraded for the drain (old server still
   reads). Without the stamp: hours of keyword-only search and ~$85.

8. Would NOT upgrade past / stepping
   Stepping tags do not help. v153 (projection activation) and v171 (input hash, no backfill) sit on every path
   to v0.60. Stepping to stable-v0.60.474.0 first would hit the same rebuild and vector loss. One jump to
   stable-v0.60.785.0 is fine once (a) the 147 -> 145 reset is in the runbook and (b) the vector-keep mitigation is
   proven or the re-embed is funded. Do not track the moving alpha tip; take the next stable.

follow-ups:
- prove t85_stamp_legacy_vectors.ts (copy E on ace-media: vectors kept after drain, then the A/B with vectors) - mitig/run.log
- CI: compare run 46933046112 failures with baseline 46934635993; decide the CI venue (ubicloud labels vs 4 structural tests) - .github/workflows
- deploy/stack/cron/jobs/nightly-sync.sh:92 `gbrain extract-links` is an unknown command on the CURRENT build too
- mem0 prefetch min_score vs the v0.60 score scale (hermes-agent plugins/memory/mem0/gbrain_recall.py parse_gbrain_results)
- external-code audit of vendor/ third-party/ rust/ native/ and the bun audit advisories (dependency-audit job)
- persist _meta.retrieval.timings into mcp_request_log.stage_timing if anyone still wants that column
- live hygiene: 29 duplicate-origin page groups (gbrain repair origin-twins --source default, preview first)
- scratch on ace-media to remove after review: /srv/ci/scratch/t_85e7b5f0 (~240 GB: dump with OAuth token
  hashes, 5 pgdata copies, openai key copy in sec/; containers t85-pg-a/b/e, network t85-int)
