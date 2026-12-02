t_85e7b5f0 gbrain fork -> upstream parity: result (daedalus-opus; rehearsal on ace-media scratch, CI work on ci-box)
Round 2 (2026-12-02, after Apollo's request-changes). Round-1 text that still holds is kept; changed parts say so.

THE TWO FACTS THAT DECIDE THE UPGRADE (measured on a full copy of live)
  1. Search is off during the projection rebuild. After the schema step every page is queued (v153) and v0.60
     search returns 0 rows until `projections drain` finishes: 1,102 s at concurrency 4, 670 s at concurrency 8.
  2. The rebuild nulls every legacy vector. After a plain drain: 0 of 1,029,117 vectors left. With round 1's
     provenance stamp run BEFORE the drain: 68,553 left (6.6%). That stamp does not work as a mitigation.
  A path that keeps the old vectors EXISTS and is proven on copy E: carry them over by text hash AFTER the drain.
  98.05% of chunks get their old vector back (1,020,065 of 1,040,319). v0.60 accepts them: `embed --stale
  --dry-run` then wants 14,536 chunks, not 966,048 (~9.1M tokens, ~$1.2, owner's call; not run). Top-10 vector
  neighbours, old vs new, on the 21 real queries: 19/21 identical, top-1 identical 20/21.
  So: do NOT upgrade in place. Upgrade blue/green (section 7). The whole green build took ~62 min on ace-media,
  and blue keeps serving the whole time.

1. PR  ANG-Ventures/gbrain-source#20 (draft, merge hold), branch daedalus-opus/t_85e7b5f0-parity-0.60.785,
   head 1e104270:
     b1ebf55f  merge upstream stable-v0.60.785.0 (e382f7eb) into master 808372ca (2 parents; land with --method merge)
     41d33baf  deploy: server image on bun 1.4.4; DATABASE_URL names sslmode (default disable)
     1ccc88c0  ci: map ubicloud-standard-* runner labels to GitHub-hosted runners
     e383ccf5  follow-up: verify reds (stale doc path, module/function-size, serial-files row)
     af4d24c4  fix own CI reds: drop the fork config TTL cache, caller-budget catch, adapter version, golden, runner tests
     1e104270  fork canaries (test/fork-features.test.ts), structural-suites.tsv regenerated

   CI. Full matrix = dispatched run 46953101981 at 1e104270. Baseline = run 46934635993 (pure v0.60.785.0 + the same
   runner mapping, same runners). The PR-event run 46953064125 also fired at 1e104270, but its profile skips the test
   matrix while verify is red, so the dispatch is the run of record.
     46953101981: 98 jobs pass, 5 fail, 0 failing test names. Every unit shard, all 32 Postgres arms, serial-tests,
     native-locks, persistence and e2e pass.
     The 5 reds, each red the same way in baseline 46934635993 (INHERITED):
       dependency-audit  bun audit: cross-spawn 7.0.6 (GHSA-ghv9-86vm-4v8m), fast-xml-parser 5.12.0 (GHSA-7cfw-w2rf-f3jc).
                         bun.lock and package.json are byte-identical to the upstream tag. See 3f.
       verify            only check:public-surface and check:schema-migration-order, which diff against our OLD master:
                         master owns v146/v147 (the fork migrations), upstream reuses them (3a). Structural to this merge.
       brainbench        "Gate: INCONCLUSIVE (corpus-bless): fixtures_hash changed, committed baseline does not match".
       test-status, full-suite  aggregators; red only because of the three above (test-status names them).
     Other PR-event workflows at 1e104270: OSV-Scanner 46953064714 (the same 2 advisories, INHERITED); Upgrade matrix
       46953064065 (fetches upstream tag v0.60.784.0 from origin, which our repo does not carry: STRUCTURAL);
       stress-changed-tests plan (500 shards needed, GitHub caps a matrix at 256: PR size, STRUCTURAL to a parity merge).
     OWN reds of round 1 (run 46933046112), all fixed and green in 46953101981:
       - 8 Postgres arms (access-folder-rules 9 fail, uploads/access/owner-writes files) + serial timeout of
         access-member-personal-sources: the fork's getAllConfig 10 s TTL cache. v0.60 writes `config` through
         executeRaw in ~30 places, and the cache was dropped only by setConfig/unsetConfig. Reads came back stale and
         broke upstream's "an access narrowing applies at once". Reproduced locally: access-folder-rules postgres
         28 pass / 9 fail with the cache, 37/0 without, 37/0 on pure upstream. The cache is DROPPED (census below).
       - export-surface golden, adapter-identity digest (SHADOW_ADAPTER_VERSION 20 -> 21), silent-read-catches:
         caller-budget additions; fixed.
       - 8 runner-label tests (ci-runner-routing x5, checkout-stall, data-safety-native, run-verify-parallel): my label
         mapping. Ubicloud-size assertions skip under the fork marker .github/fork-github-hosted-runners; the rest check
         the mapped labels. They were also red in baseline because the baseline carried the same mapping.
       - verify structural-manifest/regen-all: structural-suites.tsv regenerated.

2. Census: 44 fork commits not upstream (proved by content). Changed since round 1: the config TTL cache.
   STILL NEEDED, re-applied, and the test that now guards each one against a later parity merge:
     25e58824 per-caller rerank budget + 2000-char lexical cap
        -> test/search-caller-budget.serial.test.ts (15/15; reverting rank.ts makes 4 fail)
     44f1763d gpt-6.1-terra price row
        -> test/fork-features.test.ts "gpt-6.1-terra keeps its fork-local price row" (deleting the row turns it red)
     deploy/ (d88a1575 7969d968 e736c525 c9673aa4 e02d91ea b8521333 44dbdb5b d5ff3551 febb1b8e be24c3b8)
        -> test/fork-features.test.ts "the live stack, standby and swap tooling are present", "the server image meets
           the package.json bun floor", "the server names sslmode on its compose-network DATABASE_URL" (deleting the
           sslmode turns it red). deploy/stack/tests/*.py also exist but no workflow runs them.
     7bcdf8a3 config/ gate lists -> test/fork-features.test.ts (presence of config/operator-approvers.json,
           config/prism-always-review.txt)
     NEW, fork CI on GitHub-hosted runners (1ccc88c0) -> test/fork-features.test.ts "no workflow names an ubicloud-
           runner label" + marker present.
   DROPPED in round 2: 9bd1cfeb getAllConfig 10 s TTL cache. It breaks v0.60's access freshness (above).
     Upstream's request-scoped config snapshot (requestConfigRows) already serves repeated reads within one request.
     The 50,943 SELECTs/day it saved cost ~2 min of DB time a day at 2.5 ms. Re-measure on v0.60 before reviving it;
     a revival must invalidate on every config write path, not only setConfig.
   ABSORBED upstream / OBSOLETE / PARTIAL: unchanged from round 1 (fable-5-1, opus/sonnet/haiku-5-5, gpt-6.x rows,
     astra tiering, page_versions.title + revert, push-lock key, R5, CI pins, e2e flakes absorbed; zembed, rerank-health
     paging, unused env seams, the 0.42->0.48 title reconcile and fork schema v146/v147 obsolete; stage-timing
     persistence not carried).

3. Breaking-change list v0.48.2.0 -> v0.60.785.0
   3a schema: config.version 147 -> 344 = 199 migrations, no down path. FORK COLLISION: live holds the fork's v146/v147;
      upstream's v146/v147 would be skipped. Fix: UPDATE config SET value='145' WHERE key='version' before migrating.
      v153 queues every page for a projection rebuild; v171 adds embedding_input_hash with no backfill.
   3b runtime/config: sslmode now required for a non-local host (in PR); bun >= 1.4.4 (in PR); serve no longer
      migrates; apply-migrations needs --mode off --no-autopilot-install; search `score` scale changed (old 0.51..1.22,
      new -7.4..18.5): check the mem0 prefetch min_score.
   3c fleet call sites: no top-level command removed. Pre-existing: nightly-sync.sh `gbrain extract-links` is an
      unknown command on the current build too.
   3d outbound: telemetry off by default. self_upgrade defaults to notify upstream (a doctor run in a bare container
      reported "update available 0.60.785.0 -> 0.60.794.0"). Our stack pins self_upgrade.mode=off in the config
      template (deploy/stack/env.schema.toml), so the live stack makes no update check.
   3e licence: MIT, unchanged.
   3f external-code audit (skill external-code-ingest-audit, audit.py over the PR tree; dirs new since master):
      vendor/ (43 files): 7 HIGH, all long-blob-line in vendor/marked (minified marked, MIT). Accepted.
      third-party/ (7): 0 HIGH. Clean.
      native/ (22): 8 HIGH vendored-binary = native/locks/prebuilds/*.node (16-70 KB N-API lock addons). Their
        sha256 equals native/locks/manifest.json (zig 0.14.1, input_sha256 recorded), checked for linux-x64-glibc and
        linux-arm64-glibc. Accepted as upstream-built. A reproducible rebuild was not run (follow-up).
      rust/ (920): 2 curl-pipe-shell = rustup install text in rust/README.md and an error message in
        rust/scripts/build.ts. Neither runs anything. 7 generic-bearer-secret = UUID claim tokens in tests. 28 long
        lines in store crates/docs. Accepted.
      apple/ (48): 4 generic-bearer-secret = "synthetic-test-token" fixtures in helper/Tests. Accepted.
      Install hooks: package.json has NO preinstall/install/postinstall (master had postinstall scripts/postinstall.ts;
        upstream removed it). trustedDependencies is unchanged (@electric-sql/pglite). The server image installs with
        --frozen-lockfile --ignore-scripts.
      Dependencies vs master: added @ai-sdk/provider-utils 4.0.56, @aws-sdk/s3-request-presigner 3.1028.0,
        detect-libc 2.0.4, dev @playwright/test 1.63.0; removed gray-matter, postgres (now vendor/postgres); bumped
        @ai-sdk/anthropic, @modelcontextprotocol/sdk 1.32.1, js-yaml 3 -> 4.
      bun audit / OSV advisories, disposition:
        cross-spawn 7.0.6, critical, GHSA-ghv9-86vm-4v8m (via @modelcontextprotocol/sdk): command injection only on
          WINDOWS when spawning batch files. Our server runs on Linux. ACCEPT; take the fix with the next upstream
          stable instead of forking the lockfile.
        fast-xml-parser 5.12.0, moderate, GHSA-7cfw-w2rf-f3jc (AWS SDK XML parsing): ReDoS in the validator. To use it
          an attacker must control S3-style XML responses to the server. ACCEPT for the same reason; fixed in 5.12.1.

4. Target: stable-v0.60.785.0 (e382f7eb): stable channel, published 2026-11-28, no open issue naming it. Unchanged.

5. Rehearsal (ace-media scratch, pgvector pg16 / 0.8.5; live copy = read-only pg_dump -Fc over the Studio lane, 9.09 GB)
   before: schema 147, pages 50,960, chunks 1,029,117 (all with vectors), DB 25.7 GB
   schema 145 -> 344: 199 migrations, 128-150 s, every row count unchanged
   drain: 1,102 s (concurrency 4, copy A) / 670 s (concurrency 8, copy E); 50,960 rebuilt, 0 failed; 1,040,319 chunks
   vectors after drain: copy A (no stamp) 0; copy E (round-1 stamp before the drain, 1,100 s) 68,553 kept, 971,766 pending
   TEXT-HASH CARRY-OVER (copy E, after the drain; t85/t85_carry.sh):
     copy old (page_id, md5(chunk_text), chunk_source, vector) out of the pre-upgrade copy:  35 s, 1,029,117 rows
     drop the HNSW index: 0 s
     UPDATE: give each vectorless chunk the old vector of the same page + identical text + same chunk_source:
       951,512 rows, 771 s
       (a first attempt with the HNSW index live ran ~2,300 rows/min, ~7 h projected, and was cancelled after 27 min)
     CREATE INDEX hnsw (vector_cosine_ops), maintenance_work_mem 7GB, 8 parallel workers: 121 s (7.9 GB)
     stamp v0.60 provenance (upstream embeddingInputHash, title tier) on the carried rows: 524 s, 951,512 stamped
     vacuum analyze: 72 s
     result: 1,020,065 / 1,040,319 chunks with a vector (98.05%). All 1,020,065 also pass v0.60's current-space test
       (model label, embedded_text_hash = md5(chunk_text), 1536 dims) and carry an input hash.
       v0.60 `embed --stale --dry-run`: would_embed 14,536, would_restamp 0, failures 0.
       Left without a vector: 20,254 chunks, 36.4M chars of text (~9.1M tokens, ~$1.2). Their text changed under the
       new chunker, so they need a real embed. Not run (metered; owner's decision).
     why it is valid: v0.48 and v0.60 embed a 'title'-mode chunk as wrapChunkForEmbedding(text, buildContextualPrefix
       (title)) (functions diffed byte-identical). The carry copies a vector only onto a chunk of the same page with
       byte-identical text and source, and the stamp records the hash v0.60's own writer computes for that input.
       Limit: a page whose title changed after its chunks were embedded under v0.48 gets a vector of the old title
       prefix. v0.48 kept no input record, so this cannot be checked; the effect is a stale title prefix on those
       pages, not a wrong text.
     DB size after: 39 GB (pre-upgrade copy 23 GB on the same instance); the drain + update leave dead tuples, so
       plan disk, or VACUUM FULL / pg_repack content_chunks off-hours.
   RETRIEVAL A/B WITH VECTORS, NO API CALL (t85/t85_vec_ab.sh). Query vectors = the 21 query embeddings in the
     pre-upgrade copy's query_cache. They were created by round 1's metered A/B; nothing new was embedded. Top-10
     nearest chunks on the old copy (v0.48 vectors) vs copy E (v0.60 + carry), keyed by (slug, md5(chunk_text)):
       21 real queries, HNSW (ef_search 100):  mean overlap@10 9.90, identical top-10 19/21, top-1 same 20/21, non-empty 21/21
       21 real queries, exact scan:            mean overlap@10 9.90, identical top-10 19/21, top-1 same 20/21 (= the HNSW result, so
                                               the 2 differing queries differ in the data, not ANN noise)
       200 random chunk vectors, HNSW:         mean overlap@10 9.48, identical top-10 179/200, top-1 same 189/200, non-empty 200/200
       for contrast, before the carry (68,553 vectors): mean overlap@10 8.71, identical 15/21, top-1 19/21. The 21
       queries are recent session text and the 68,553 kept vectors were v0.48's most recent embeddings, which is why
       even that number looks good. The random-vector arm is the unbiased one.
     The full CLI search A/B (rerank + keyword + vector) needs a query embedding per query, a metered call. Per the
     operator, none was made. Round 1's CLI numbers (old 20/20 non-empty; new without vectors 9/20) stay as they were.
   CUTOVER PROBE (t85/t85_serve_time.py): v0.60 `serve` (stdio MCP) started against copy E, launch -> first search
     response: initialize 0.63-0.86 s, first search
     response 1.43-1.65 s (3 runs; container start included). No key exists here, so search runs keyword-only: the long
     real session-text queries return 0 rows, the same as round 1's keyword-only arm; a short keyword query ("incident
     review prism") returned 5 rows in 1.34 s. The live server has its embedding key, so its vector arm uses the carried
     vectors. Cutover gap = gbrainctl up + ~1.5 s to the first answer; gbrainctl up itself was not timed (no live compose
     on scratch).

6. Standby: unchanged from round 1. Physical streaming replays the migration and the drain (5.03 GB + 48.6 GB of WAL;
   the local replica kept up). New: the carry adds roughly the size of the rewritten rows and the rebuilt index
   (~7.9 GB index, plus the UPDATE's heap/TOAST). On the blue/green path all of this happens in gbrain_v060 inside the
   SAME cluster, so it streams to the NAS too. The live slot cap is 8 GB: expect `wal_status lost` and plan
   `standby seed --reseed` (~10 min) after step 4, before re-enabling the swap. The NAS server/cron images must be at
   the new revision before the standby is ELIGIBLE.

7. Live upgrade runbook (Apollo). BLUE/GREEN inside the live cluster. Times are ace-media measurements.
   0. Pre: merge #20 (--method merge), pin hosts/studio.toml at the merge sha, gbrainctl build on studio + nas-fleet.
      Pause gbrain-stack-watch 70c54de14efe and gbrain-standby-watch dd1e1edb0001.
   1. Backup: gbrainjob run pg-backup (restic) + a local pg_dump -Fc (round 1: 141 s over the Studio lane).
   2. Pause writers: docker exec gbrain-cron-1 rm /state/ARMED; no nightly in the window.
   3. Green: CREATE DATABASE gbrain_v060; pg_restore -j8 the dump into it (1,256 s). Blue keeps serving `gbrain`.
   4. On gbrain_v060, from a one-off container of the NEW image (DATABASE_URL ...?sslmode=disable):
        UPDATE config SET value='145' WHERE key='version';
        gbrain apply-migrations --yes --mode off --no-autopilot-install                      (128-150 s)
        bun t85/t85_stamp_legacy_vectors.ts                                                    (1,100 s; optional, see note)
        gbrain projections drain --concurrency 8                                               (670 s)
        t85/t85_carry.sh steps, with blue `gbrain` as the old-vector source (psql COPY out of gbrain | COPY into
          gbrain_v060; the two DBs share the cluster but not a query):
          copy old vectors 35 s; DROP INDEX idx_chunks_embedding; UPDATE 771 s;
          CREATE INDEX ... USING hnsw (embedding vector_cosine_ops) with maintenance_work_mem >= 7GB
          (session SET; the cluster needs shm for it) 121 s; t85_stamp_legacy_vectors.ts 524 s; VACUUM ANALYZE 72 s
        gbrain embed --stale --dry-run   -> expect ~14.5k chunks. Embedding them (~$1.2) is the owner's call;
          search works without them (keyword arm only for those chunks).
        gbrain doctor --only text_projection_readiness,schema_version
      Note: copy E ran the stamp BEFORE the drain as well (round 1's attempt), and that is the proven sequence. The
      carry matches on text alone, so it should cover the 68,553 pre-stamp rows without it. Keep the pre-stamp for an
      exact replay of the proof; drop it to save ~18 min.
   5. Verify on green: t85/t85_vec_ab.sh against blue (expect >= 19/21 identical top-10); mem0 min_score against the
      new score scale; MCP search shape.
   6. Cut over: point GBRAIN_PG_DB at gbrain_v060, gbrainctl up. Re-arm cron and run nightly-sync once: the
      incremental import catches the window's brain-repo writes.
   7. Standby: reseed if the slot was lost, rebuild the NAS images, then `standby status` must read FRESH ELIGIBLE.
   Total measured green build (steps 3-4 with the pre-stamp): 1,256 + 150 + 1,100 + 670 + 36 + 771 + 121 + 524 + 72
     = 4,700 s, about 78 min (about 60 min without the pre-stamp). Blue serves the whole time.
   Rollback: free until step 6. After step 6, flip GBRAIN_PG_DB back to gbrain with the old images: the window's writes
     are lost and the nightly re-import restores the corpus. Keep blue 7 days.
   In place is NOT recommended: search is down for the drain and stays partial through the carry (~25 min more).

8. Would NOT upgrade past / stepping: unchanged. Stepping tags do not help (v153 and v171 sit on every path).
   One jump to stable-v0.60.785.0 is safe with the 147->145 reset and the carry. Take the next stable, not the alpha tip.

9. The OpenAI key copy (round 1): what it was used for and what it cost
   It sat at /srv/ci/scratch/t_85e7b5f0/sec/openai-key on ace-media. It was shredded at the start of round 2, before
   any other step; no other copy was found in the scratch (grep for sk- patterns matched only brain content inside
   search results). Its only reader was t85_ab.sh (round-1 CLI A/B). Usage: 5 full arms x 20 queries + 1 probe =
   101 `gbrain search` runs. Each made at most one query-embedding call (text-embedding-3-large); no expansion key was
   present. Query text was 25,162 bytes per pass, so the upper bound is ~32k tokens, ~$0.004. The OpenAI usage page is
   the ground truth. Round 2 made NO metered call: no key exists in any environment it ran.

deviations: none on live (read-only reads of the Studio over ssh; containers and DBs on ace-media scratch only).

follow-ups:
- embed the 14,536 stale chunks after the cutover (~9.1M tokens, ~$1.2), owner's call
- next upstream stable: retake bun.lock for cross-spawn >= 7.1.0 and fast-xml-parser >= 5.12.1 (3f)
- deploy/stack/tests/*.py run in no workflow; wire them into CI (deploy/stack/tests)
- deploy/stack/cron/jobs/nightly-sync.sh:92 `gbrain extract-links` is an unknown command on the current build
- mem0 prefetch min_score vs the v0.60 score scale (hermes-agent plugins/memory/mem0/gbrain_recall.py)
- reproducible rebuild of native/locks/prebuilds against manifest.json (zig 0.14.1)
- 29 duplicate-origin page groups (gbrain repair origin-twins --source default, preview first)
- the Upgrade-matrix workflow fetches upstream tags from origin; push upstream stable tags or point it at upstream
