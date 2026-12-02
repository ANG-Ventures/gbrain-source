t_f628f63e gbrain v0.60 upgrade: runbook v2 (daedalus-opus). Rehearsed on ace-media scratch (/srv/ci/scratch/t_f628f63e,
isolated pg16 = the live compose pin pgvector@sha256:1d533553, --network none, role gbrain). No live write. No metered
call: no embedding/LLM key exists in any environment these runs started, and the rehearsal containers have no route out.
Runbook: t85/v2/RUNBOOK.md. Scripts: t85/v2/*.sh|sql|ts|py. Evidence (aggregates only, no row text): t85/v2/evidence/.

ANSWER TO STEP 1: the 959,867 "zeroentropyai:zembed-1" vectors are OpenAI text-embedding-3-large vectors with a wrong
label. Carry is valid; the label is corrected on green with an audit note (config key audit.t85_embedding_label_correction).
  What wrote the label: upstream bug #2846. upsertChunks wrote `chunk.model || DEFAULT_EMBEDDING_MODEL`, and since
  v0.36.2.0 (cdba533a04, 2026-05-18) DEFAULT_EMBEDDING_MODEL = 'zeroentropyai:zembed-1' (src/core/ai/defaults.ts:20 at
  058f448b9a = v0.42.57). The embed path builds ChunkInputs with no model, so every vector it wrote got the zembed label
  while the vector itself came from the configured model (openai, 1536). Fixed upstream in 5aa4795c04 / e1919fab9f
  (2026-07-23) and 176836f84d (2026-07-28); live got the fix with the v0.42.57 -> v0.48.2 parity upgrade (2026-09-04).
  The data lines up exactly: zembed label 2026-07-09 08:28Z .. 2026-09-02 10:34Z, openai label 2026-09-05 10:30Z on, no
  overlap (evidence/round-a/10-provenance.out). The fork's real zembed vectors lived in a separate column,
  embedding_zembed halfvec(2560) (b8746ca73c), dropped 2026-07-20; every vector in `embedding` is vector(1536).
  The data proof (pre-upgrade copy, 11-provenance-exact.sql): 6,441 chunk texts exist under both labels. 3,661 of the
  pairs are two INDEPENDENT embeddings (different vector bytes, different pages, written 52-100 days apart, one labelled
  zembed, one openai): median cosine 0.99996, 3,263 >= 0.99, 3,622 >= 0.95, minimum 0.669. Two different models put the
  same text at unrelated positions; only one embedding space gives ~1. The other 2,780 pairs are byte-identical copies
  (cosine 1.0) and prove nothing either way, so they are not counted as evidence. Same space: CARRY VALID.
  The re-embed cost that a different space would have forced, for the record: 1,034,601 chunks, 2.59 G chars
  (~646 M tokens, ~$84 at $0.13 / 1M tokens). Not needed.

1. Vector provenance -> above. Two more facts the carry needs (12/13-*.sql, evidence/round-a):
   - Input tier. Same text on two pages with DIFFERENT titles: zembed-labelled pairs median cosine 0.990 (55,359 pairs,
     only 17 >= 0.9999); same text on pages with the SAME title: median 0.99996 (4,638 pairs). So the legacy vectors
     were built from the title-prefixed input ('title' tier), as the stamp records. Bound on the exception (upstream
     #3507: before 2026-07-28 a plain re-embed dropped the prefix): at most ~2% of the legacy vectors are raw-text
     vectors on title pages (17 of 55,359 pairs look raw on both sides). They are carried; their effect is a missing
     title prefix, not wrong text. A full re-embed is the only way to remove them (owner, below).
   - Title drift. v0.42 never recorded the input. A page updated after its vector was made may have a different title
     now (the fork's 2026-09-05 title-precedence reconcile, 37fe2d044c, rewrote titles without re-embedding). 12,468
     legacy vectors sit on 5,701 pages updated more than a day after the vector; every other vector is on a page not
     updated since (no case in between). Those 12,468 are NOT carried.

2. Carry correctness. There is no external carry any more. v0.60's own projection rebuild keeps or drops each row's
   OWN vector (planProjectionKeep, src/core/page-state/projections.ts:164): a stored row keeps its vector when its
   identity (text, source, symbol fields) is unchanged at its index, or moves to the same chunk's new index; it is kept
   only if labelled the write target's model, embedded_text_hash = md5(chunk_text), and its recorded input hash equals
   the hash v0.60 computes for the current page. No row receives another row's vector, no join across pages or sources,
   deleted pages are never rebuilt (projectionJobProbes: deleted_at IS NULL), duplicates keep their own vectors.
   So the upgrade (a) corrects the label (20-label-correct.sql) and (b) records the input hash on the rows that pass a
   fail-closed gate (21-stamp.ts) BEFORE the drain; the drain does the rest.
   Proof on the restored copy (40-verify.sql, evidence/round-a/verify.out; the e2e run repeats it, section 7):
     V1 vectors on green after the drain: 1,007,584; with no pre-upgrade row of the same id: 0
     V2 of those, same row but different page (source, slug): 0; different text: 0; different chunk_source: 0;
        different vector bytes: 0
     V2b the old duplicate (page, text, source) groups: 4,628 member rows; 3,927 kept with a vector; holding another
         member's vector: 0
     V3 left for re-embedding: 32,735 text chunks, 45.0 M chars = 20,376 new rows (the v0.60 chunker split text
        differently) + 12,359 same-text rows dropped by the gate (all G3: page updated after the vector) + 0 others
     V4 every kept vector: label openai:text-embedding-3-large, input recorded, text hash correct; 50,960/50,960 pages
        sealed; projection queue empty
   Rows the build re-embeds after cutover (owner's call, cost below): 27,017 chunks, 29.1 M chars, ~7.3 M tokens,
   ~$0.95. The other 5,718 vectorless chunks sit on pages with frontmatter embed_skip, which v0.60 never embeds.

3. The stamp. 21-stamp.ts imports v0.60's own writer pieces (embeddingWriteTarget, embeddingInputContext,
   embeddingInputHash, plainEmbeddingTier: the same calls as stampEmbeddingInputs and the keep plan) and writes through
   v0.60's own engine (PostgresEngine.executeRaw), so it needs no separate driver: round 2's stamp died importing
   ../app/node_modules/postgres, which v0.60 vendors. The model context is read from the write target, after the label
   correction, so no zembed-labelled row gets an OpenAI-context hash (the round-2 defect). Gate, each rule fails closed:
     G1 1536-wide vector in `embedding`, labelled the write target's model   G2 embedded_text_hash = md5(chunk_text)
     G3 live page, not updated after the vector was made                     G4 text modality, mode title/none
   Census on the copy: stamp 1,016,649; G3_page_updated_after_vector 12,468; nothing else. 203 s.
   v0.60's stale check (`gbrain embed --stale --dry-run --json`) after the drain: would_embed 27,017, would_restamp 0,
   failures 0. Reconciled (41-stale-reconcile.sql): vectorless text chunks 32,735 = 27,017 (would_embed, exactly) +
   5,718 on embed_skip pages; carried vectors on skipped pages 0; page signatures all NULL (no drift arm). So every
   un-carried chunk v0.60 would ever embed is counted stale, and no carried chunk is.

4. Schema. Matched pg_dump -s -O -x of a fresh v0.60 init (70-fresh.sh) vs green, classified per block
   (71-schema-compare.py; evidence/round-a/diff-before.txt, diff-after.txt). The same 23 blocks as the outside read:
     KEEP, equal after normalization (6 tables, column ORDER only: ALTER TABLE ADD COLUMN appends; same columns, types,
       defaults): content_chunks, minion_jobs, oauth_clients, page_versions, pages, session_context_state. A rewrite
       would only reorder columns; no SQL.
     KEEP, justified artifact (2): EXTENSION pg_stat_statements + its COMMENT. The live cluster preloads it
       (postgresql.auto.conf travels with the volume) and ops read it; gbrain never creates it.
     FIX (2, whitespace-only function bodies): auto_enable_rls(), bump_page_generation_clock_fn(): CREATE OR REPLACE with
       the fresh text (72-schema.sh extracts it from the fresh dump). update_page_search_vector(): the only difference is
       pg_dump's trailing SET lines; it disappears once the tables below are gone. No SQL.
     DROP (12 blocks, 73-schema-cleanup.sql): zembed_suppress_duplicate_terminal_onset() (0 triggers);
       book_pages_backup_20260725_full (3,814 rows), truncated_book_pages_backup_20260725 (451),
       embed_skip_backup_20260725 (2,264), embedding_runs (8) with their ROW SECURITY blocks and embedding_runs_pkey;
       mcp_request_log.stage_timing (20,231 values; v0.60 never writes it; nothing in hermes-home or hermes-agent
       reads it). All stay in blue (kept 7 days), in the pre-upgrade dump and in restic. No reader in v0.60 src/.
     OWNER (1): INDEX pages_live_origin_key, deferred by v257. 29 duplicate-origin groups, 58 live pages, 17 of the
       groups with identical content hashes. Fix: `gbrain repair origin-twins --source default` (preview, writes
       nothing), then its apply, which builds the index. It must run on the source's canonical owner host (the rehearsal
       refused: not_owner_host), i.e. in the live cron container after cutover.
   After the drops and the two function replacements: 9 blocks left = 6 column-order + 2 pg_stat_statements + 1 origin
   index; 0 real differences.

5. Routing and fences.
   Routing: the cutover is a DATABASE RENAME, not a re-pointing. With every client stopped and connections refused:
     ALTER DATABASE gbrain RENAME TO gbrain_v048; ALTER DATABASE gbrain_v060 RENAME TO gbrain;   (one transaction)
   so no caller changes its target and none can be left behind. Callers that name `gbrain` and therefore need no edit:
   compose cron PGDATABASE (deploy/stack/docker-compose.yaml:132) and healthcheck (:42), server entrypoint
   GBRAIN_PG_DB default (deploy/stack/server/entrypoint.sh:25), cron pgpass (cron/entrypoint.sh:17), pg-backup
   (PG* env), ingest-chunked (cron/lib/ingest-chunked.sh:175), swap page probe (gbrain_swap.py:188), host launcher
   ~/gbrain/gbrain:43 (ANG-Ventures/gbrain), hermes-home gbrain_daily_digest.py:407,418, books-import-detached.sh:68,
   books-drain-to-green.sh:36, gbrain-pg-ingest-watch.sh:22-24, gbrain-restore-drill.sh:104, gbrain-offhost-restore-
   drill.sh:234+, legacy gbrain-pg-backup.sh:88,98. The physical standby replays the rename (it is a catalog change).
   The images must change at the same moment: stop old server+cron, rename, start new server+cron (RUNBOOK 13-15).
   Drill (80-cutover-drill.sh, evidence/round-a/80-cutover-drill.out): rename 0 s; v0.60 search on `gbrain` 5 rows;
   rollback rename 0 s, blue fingerprint (page count + md5 over source/slug/content_hash) unchanged, v0.48 search 5 rows.
   Writers during the build window (named) and their handling:
     DB-only, FENCED (fail loudly, nothing silently lost): MCP writes from agents (put_page, delete, capture, link,
       timeline, takes), host `gbrain` CLI imports/admin (~/gbrain/gbrain), books-import-detached.sh /
       books-import-sharded.sh, any resident write worker. mcp_request_log of the pre-upgrade copy: 0 non-search
       operations in 30 days (50,191 search), so the measured cost of the fence is ~0 refused writes.
     Disk-backed, QUEUED (they write files; blue's import is held, green's first nightly imports them): inbox-filer.py
       incl. the capture journal (brain/topics/capture-journal, PR 22), session export ingest (eed7743d0c5f),
       workflow-observer gbrain-sync.py (2127ecdb32ee), media-brain-bridge (b58ba0975e41). The nightly sync (cron,
       nightly-sync.sh) is the only importer: disarmed for the window (rm /state/ARMED, and no run in flight).
     Operational tables the read path writes stay writable on blue (OAuth token mint, request/spend logs, query cache,
       telemetry, session context; allowlist in 50-fence.sql). Their window rows do not move to green: clients re-mint a
       token on 401 (gbrain_recall.py:360 does), logs restart on green. Declared, not replayed.
   The fence (50-fence.sql): default-deny statement triggers on every public table except that allowlist. Proven on
   both builds: v0.48 (51-fence-test.sh): search works (5 rows), `gbrain put` refused rc 1 "gbrain maintenance fence
   (t_f628f63e): INSERT on pages refused", raw UPDATE refused, operational INSERT accepted, fence_off restores writes.
   v0.60 on green (80-cutover-drill.sh): search 5 rows, put refused rc 1.
   Rollback that loses nothing: green is cut over FENCED. Until the fence is lifted on green (RUNBOOK 17), rollback is
   a rename back and nothing can be lost (drilled above). After the lift, rollback = rename back + replay the pages
   green took since the lift (81-rollback-replay.sh: read with v0.60 `get --include-content`, write with v0.48 `put`,
   or `delete`). Drill (82-lift-drill.sh): 3 DB-only writes on green after the lift (create, update, delete) -> ledger
   3 pages -> replay -> "replay check: 3 equal, 0 different", rollback 4 s. Limits: the replay covers pages; derived rows
   (links, timeline, facts) are rebuilt by blue's own import/cycle from those pages; operational rows are not replayed.
   Standby fence (proposed/deploy-stack-maintenance-fence.patch + proposed/test_maintenance_fence.py): a
   <stack>/MAINTENANCE marker makes `standby status` ELIGIBLE=no even when FRESH (during the window the standby
   streams green's build WAL) and makes swap preflight refuse a swap from a host that has one. 6 new tests pass with
   the patch, 3 fail without it (revert check); the stack's own suite 152 passed, 1 skipped with the patch.

6. Consumers of the search score. v0.60 (score-contract.ts, #7156) puts the rerank/rank score in `score` and keeps the
   fused score it replaced as `fused_score`. Measured, no key and no reranker (60-score-ab.sh, 20 fixed operator
   queries, keyword arm, evidence/round-a/60-score-ab.out): v0.48 scores 0.488..1.415 (median 0.776, 154/160 >= 0.5);
   v0.60 unreranked scores 0.462..1.383 (median 0.840, 144/156 >= 0.5), no fused_score on unreranked rows. So the fused
   scale did not move; `fused_score ?? score` is the old scale on both versions. The reranked v0.60 scale (-7.4..18.5)
   is the outside read's wire fixture; the reranker was not called here.
   a. hermes-agent plugins/memory/mem0/gbrain_recall.py:241-245 (min_score filter, default 0.5 at :55; live
      ~/.hermes/mem0.json sets no min_score) and :268 (percent). Change: gate on fused_score else score
      (proposed/hermes-agent-gbrain_recall.patch); the pointer's `score` is that value, so :268 renders 0.51..1.22 as
      today and never 1850%. Proof: proposed/test_gbrain_recall_score_scales.py 4 passed patched, 3 failed unpatched.
      Load: the memory plugin runs inside every gateway: GATEWAY RESTART needed. Used by prefetch and mem0_search docs
      (__init__.py:1714, :1910, :2259). Land BEFORE cutover: it is correct on v0.48 too (no fused_score there).
   b. ~/gbrain/rail_render.py:44 on the Studio (untracked; not in any repo): `[round(score*100)%]`. Change: use
      `r.get('fused_score', r.get('score', 0))`; better, print the rank. Per-call CLI, no restart. Track the file in
      ANG-Ventures/gbrain while at it. ~/gbrain/rail.sh passes JSON through, no change.
   c. hermes-home scripts/grounding.sh:114-115 prints score=X.XXX, no floor. Change: print fused_score when present
      (same one-line rule); cosmetic for its readers. Per-call, no restart.
   d. hermes-home cron/scripts/gbrain_daily_digest.py: no score use. DB name: no change needed (rename). Reranker
      (:361-376): v0.60 writes only rerank-failures-YYYY-Www.jsonl (same `ts` field the digest parses) and never the
      fork's rerank-health-state.json; live has no such file today (audit dir read 2026-12-02), so the digest falls
      back to the failures log as designed. Runbook step 16 checks the file is absent. Per-run script, no restart.
   Not affected: rail.sh, distill-autowrite.py (consumes rail text), gbrain-prefetch-overrun-monitor.py,
   verifier/eval.py (no gbrain score).

7. End-to-end rehearsal of v2 on a fresh restore: see "E2E" below (90-e2e.sh, evidence/e2e/).

E2E (90-e2e.sh on a FRESH cluster, ace-media, 32 cores; evidence/e2e/e2e.out + e2e-tail.out), in runbook order:
   R0  restore the 08:31 dump as blue (stand-in for live; not a live step)    439 s   0 restore errors, v147, 50,960 pages
   R2  fence blue                                                                1 s   48 fenced / 22 allowlisted; probe
                                                                                       UPDATE refused by the fence
   R3  authoritative snapshot, pg_dump -Fc -Z1 of fenced blue                  222 s   13.4 GB, LSN 5/2DFF0000
   R4  restore it as gbrain_v060                                               418 s   0 errors, same counts
   R5  fence off on green, 147 -> 145                                            1 s
   R6  apply-migrations (199 schema steps + every orchestrator, empty ledger)  360 s   version 344
   R7  label correction                                                        241 s   959,867 rows
   R8  stamp (v0.60 writer)                                                    175 s   census stamp 1,016,649 / G3 12,468
   R9  drain                                                                   616 s   50,960 rebuilt, 0 failed
       HNSW 82 s, vacuum analyze 57 s, verify 68 s, stale check 1 s: V1-V4 identical to section 2 (1,007,584 kept,
       every mismatch count 0), would_embed 27,017, would_restamp 0
   R10 schema cleanup + compare                                                  4 s   9 blocks left as in section 4,
                                                                                       + the 5 fence functions
   R11 fence green, cutover rename                                               1 s   v0.60 search on `gbrain` 5 rows,
                                                                                       put refused while held
   R12 rollback H (rename back)                                                  0 s   blue fingerprint unchanged, v0.48
                                                                                       search 5 rows
   R13 cutover again, lift, 3 DB-only writes on green, rollback L + replay       4 s   replay check 3 equal, 0 different
   R15 final cutover, fence functions dropped                                          serving 344; schema vs fresh: 9
                                                                                       blocks = 6 column order, 2
                                                                                       pg_stat_statements, 1 origin index
   Window on ace-media, fence to cutover (R2-R11): 2,248 s (37.5 min). Search serves from blue the whole time; only
   content writes are refused. The Studio's postgres runs at cpus 2.0 / 14 GB, so plan up to ~3x for R3, R4, R6-R9
   (about 1 h 50 min); the cutover itself is stop server+cron, a 1 s rename, gbrainctl up.
   One honest note: the first pass of R13 stopped at its setup step, because blue's fence (correctly) refused the
   drill's own DELETE of earlier probe pages; the drill now lifts blue's fence for its setup only, and the replay lifts
   it before writing (as RUNBOOK R2 does). R13 and R15 were rerun on the same cluster right after the fix
   (e2e-tail.out); R0-R12 are the uninterrupted first pass.

Live reads (read-only, all on the Studio over the worker's `ssh studio`):
  - ~/.hermes/runtime/hermes-agent: git remote -v, git log -1, grep min_score in plugins/memory/mem0/gbrain_recall.py
  - ~/gbrain/rail_render.py (cat); ~/.hermes/config.yaml (grep mem0_gbrain: none); ~/.hermes/mem0.json (the
    mem0_gbrain block, keys without cred/secret: enabled, total_deadline_s)
  - docker exec gbrain-server-1 ls /gbrain /gbrain/.gbrain /gbrain/.gbrain/audit; ls ~/gbrain/.gbrain/migrations and
    wc completed.jsonl (0 lines: the live migration ledger is empty, so apply-migrations runs every orchestrator)
  - docker exec gbrain-pg df -h (data volume) and pg_database sizes (gbrain 30 GB); docker network ls (gbrain_default)
  Everything else ran on the 08:31 dump on ace-media.

Left for the owner:
  1. Approve the runbook run itself (a fenced window of ~70 min on the Studio, RUNBOOK.md).
  2. Embed the 27,017 chunks the stale check names after cutover (~7.3 M tokens, ~$0.95): needed for vector recall on
     the 20,376 re-chunked rows and the 12,359 title-drift rows. Without it those chunks are keyword-only.
  3. Accept the residual ~2% raw-text legacy vectors on title pages (#3507), or order a full re-embed instead
     (~646 M tokens, ~$84, hours of rate-limited calls) and skip the carry.
  4. origin-twins: preview then apply `gbrain repair origin-twins --source default` after cutover (29 groups, 58 pages).
  5. Land three changes before the window: the gbrain_recall.py patch (hermes-agent, gateway restart), the standby
     maintenance-fence patch (gbrain-source deploy/stack), rail_render.py/grounding.sh lines (cosmetic).
  6. Drop the fork artifacts on green (73-schema-cleanup.sql) or keep any of them; blue keeps them 7 days either way.

deviations: none on live. Rehearsal containers/DBs on ace-media scratch only; removed at the end with readback
(container count 0, /srv/ci/scratch/t_f628f63e gone). The source dump is untouched: 9,086,039,174 bytes, mtime 08:31:56.

follow-ups:
- gbrain-source deploy/stack: land proposed/deploy-stack-maintenance-fence.patch (+ its test) before the window
- hermes-agent plugins/memory/mem0/gbrain_recall.py: land proposed/hermes-agent-gbrain_recall.patch, gateway restart
- ~/gbrain/rail_render.py is untracked on the Studio (score printer); track it in ANG-Ventures/gbrain
- deploy/stack/tests/*.py still run in no CI workflow (152 pass locally with the patch)
