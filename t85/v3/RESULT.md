t_155ff341 gbrain v0.48.2 -> v0.60.785 upgrade, RUNBOOK v3 (daedalus-opus). Rehearsed end to end on ace-media scratch
(/srv/ci/scratch/t_155ff341): an isolated pg16 cluster (the live compose image pgvector@sha256:1d533553, --network
none) running the LIVE postgres settings (pg_settings read 2026-12-02) and, from the window on, capped to the LIVE
container limits (2 CPUs, 14 GiB, shm 8 GiB). The 08:31 pre-upgrade dump (/srv/ci/scratch/t_85e7b5f0/dump, untouched)
stands in for live blue. No live write. Metered calls: 18 (section 1). Runbook: t85/v3/RUNBOOK.md; one page:
t85/v3/CHECKLIST.md; scripts t85/v3/*; evidence (aggregates only, no row text, no slug) t85/v3/evidence/.

Supersedes t85/v2 where the rulings of 2026-12-02 differ. Deleted from v3 (kept in v2 for history): 10-13 provenance
SQL, 20-label-correct.sql, 21-stamp.ts (vector carry), 81-rollback-replay.sh and 82-lift-drill.sh (lossless rollback
after the lift), proposed/deploy-stack-maintenance-fence.patch (the marker).

1. VECTORS (ruling 1): nothing is carried; v0.60's own rebuild drops every old vector, v0.60's own embed writes them all.
   a. The rebuild alone, with no label fix and no stamp, keeps NO vector (30-green.sh 6f, evidence/e2e):
        after `projections drain` (50,960 rebuilt, 0 failed): 1,040,319 chunks, 0 with a vector; 50,960/50,960 pages
        sealed; projection queue 0. So "no carry" needs no extra SQL: the keep plan refuses every legacy row (no
        recorded input hash), exactly as the v2 work predicted.
   b. Population, exact: `embed --stale --dry-run` -> would_embed 1,034,601; reconcile: 1,040,319 text chunks =
      1,034,601 + 5,718 on embed_skip pages (v0.60 never embeds those); 0 budget-held.
   c. Tokens, exact. The live command (`embed --stale --max-usd`) ran over the whole population against a local
      OpenAI-compatible mock (52-embed-endpoint.ts, OPENAI_BASE_URL; 0 metered calls) that counts every request's
      inputs with cl100k_base, the text-embedding-3 tokenizer:
        FULL run: 58,176 requests, 1,034,227 inputs, 651,550,394 tokens, 2,654,481,150 chars, 1,010 s wall
        the real sample (below): 17 requests, 192 inputs, 126,719 tokens
        8 pages / 123 chunks the mock refused (its tokenizer threw on text quoting "<|endoftext|>"; fixed in 52):
        v0.60 counted them as failures and left them stale (would_embed 123 after FULL), and the resume run embedded them.
        Their tokens: [TAIL]
      Total: [TOTAL_TOKENS] tokens over 1,034,601 chunks. Per request: mean 11,200 tokens, median 1,343, p95 62,806,
      max 158,261 (OpenAI's per-request cap is 300,000); max 2,038 tokens per input (limit 8,191: nothing truncated);
      at most 100 inputs per request; model text-embedding-3-large, dimensions 1536 on every request.
      Counting method checked against OpenAI's own bill: on the 17 real calls tiktoken = usage.prompt_tokens exactly
      (126,719 = 126,719), and on the special-token probe 24 = 24.
   d. The embed path with REAL calls, 192 chunks (58-embed-sample-real.sh): v0.60 `embed --slugs <17 pages> --max-usd
      0.05` on green, through a relay -> counting proxy -> api.openai.com with the live key (1Password ref of
      env.schema.toml "openai-key"; the app container never held it; file 0600, shredded after): rc 0, 17 calls all
      200, 192/192 chunks got a 1536-dim vector labelled openai:text-embedding-3-large with the input hash recorded
      and the text hash right, mean norm 1.0000. One more call (58c) proved OpenAI accepts text quoting tokenizer
      special tokens (200, 24 tokens) - the 8 pages in c will embed live.
      METERED CALLS MADE BY THIS CARD: 18 (17 + 1), 126,743 tokens, $0.0165.
   e. Stop and resume (56-embed-full.sh drill, on 1,000 pages whose vectors were nulled again after FULL):
        run A, a rate-limit wall (mock 429 after 40 requests): v0.60's embed-retry waits ~45-75 s and retries up to
          5 times per page, then fails that page and goes on; stopped by `docker stop` (SIGTERM) after 340 s:
          rc 143, "aborted (SIGTERM)", 203 chunks banked (stale 8,485 -> 8,282).
        run B, operator stop: SIGTERM after 90 s: rc 143, 46 chunks banked (8,282 -> 8,236). [B_NOTE]
        run C, the same command again: rc 0, embedded exactly the 8,236 still stale (incl. the 123 of c) across 958
          pages, then stale 0 and 1,034,601 vectors = the population. Nothing is re-sent that was banked.
        Concurrency: the mock held each answer 1.5 s in runs B and C: v0.60 keeps at most 10 requests open (20 workers
        clamped to the client pool, embed-concurrency.ts), measured max_inflight 10.
      So: the job can be stopped at any time (docker stop) and resumed by running the same command; work done is kept.
   f. Live estimate: section "Live embed estimate" below.

2. POINT OF NO RETURN (ruling 2). RUNBOOK step 16 lifts the fence on green; it is marked as the point of no return in
   the runbook, the checklist and here. Before it, rollback R1 = rename back (rehearsed: R1 below). After it, no
   rollback: fix forward; blue (gbrain_v048, closed) kept 7 days and the pre-upgrade dump stays. 81-rollback-replay.sh,
   82-lift-drill.sh and every lossless-rollback-after-lift sentence are gone.

3. FENCE AND THE APPLICATION ROLE (ruling 3).
   The application role cannot be demoted: `gbrain` is the cluster's bootstrap superuser (pg_roles oid 10, live read
   2026-12-02) and Postgres refuses: "ERROR: permission denied to alter role. DETAIL: The bootstrap user must have the
   SUPERUSER attribute" (reproduced on the rehearsal cluster). So the window moves the NAME (53-window-role.sql):
     OID 10 -> gbrain_owner (the operator, local socket only); a new role takes the name `gbrain`: NOSUPERUSER, owns
     nothing, BYPASSRLS (all 70 tables have RLS on with 0 policies), OID 10's own SCRAM verifier copied inside the
     server (every client's password works; all gbrain roles are SCRAM on live; a rename keeps a SCRAM verifier).
     Grants (54-window-grants.sql): SELECT on everything; INSERT/UPDATE/DELETE only on the 22 operational allowlist
     tables present; USAGE only on their 9 sequences; no TRUNCATE; no CREATE (schema public gives PUBLIC USAGE only).
     The renames need a second superuser (Postgres refuses to rename the session user): gbrain_maint, window-only.
   Layer 2, the trigger fence (50-fence.sql), now over every user relation of kind r/p in every user schema,
   partitions included, plus a ddl_command_start event trigger that refuses all DDL.
   Proof on fenced blue as the APPLICATION (51-fence-probe.sh; evidence/e2e W3c):
     read pages OK 50,960 | INSERT/UPDATE/DELETE/TRUNCATE: permission denied | COPY: refused | nextval(pages_id_seq):
     permission denied | CREATE TABLE, CREATE SCHEMA, ALTER TABLE .. DISABLE TRIGGER: refused by the fence |
     SET session_replication_role=replica: permission denied | operational INSERT (mcp_request_log): OK.
   ... and as the OWNER: INSERT, COPY, TRUNCATE (unreferenced table), CREATE TABLE, DISABLE TRIGGER: refused by the
     fence; nextval: allowed (owner, allocator only; put back with setval in the probe).
   The four holes of the outside read, on a scratch database that HAS the shapes (51b-fence-holes.sh):
     direct child-partition INSERT: owner -> fence, app -> permission denied
     second-schema INSERT: owner -> fence, app -> permission denied (no USAGE on the schema)
     a table created after the fence: owner and app -> refused by the DDL fence
     sequence nextval: app -> permission denied; owner -> allowed. Owner nextval is allocator state only: after the
       snapshot blue's sequences are copied nowhere, and a rollback to blue keeps ids unique (a gap, never a reuse).
     rows landed 0, tables created 0.
   Live census (read 2026-12-02): 0 child partitions, 0 partitioned tables, one schema (public), 70 base tables, 42
   sequences, 1 event trigger (auto_rls_on_create_table), all 112 relations owned by gbrain.
   Real builds as the application on fenced blue (59-build-probes.sh): v0.48 CLI search 5 rows, MCP stdio search 5
   rows (isError none), CLI put rc 1 "permission denied for table pages".
   Not rehearsable here: the live server's postgres.js pool reconnecting after swap_in cuts OID 10's sessions. The
   runbook reads it back (step 3: pg_stat_activity usename for postgres.js = gbrain, and rail search rows).

4. STANDBY (ruling 4). The marker patch is dropped. RUNBOOK step 1: no swap in the window; READBACK `gbrainctl swap
   status` -> SWAP=status open=- and the swap lock free, on the Studio and on nas-fleet. Read on the Studio 2026-12-02
   (read-only): two swaps, both state=ok; `SWAP=status open=-`; lock free. gbrain-standby-watch only pages (its
   source: it never swaps); swaps happen only by an operator's `gbrainctl swap`.
   Step 15 after cutover: standby in recovery, pg_last_wal_replay_lsn() >= RENAME_LSN, the same database OIDs on both
   hosts, image revision M on both, slot active/reserved. Drilled on a REAL physical pg16 standby (57-standby-drill.sh,
   evidence/57-standby-drill.out): RENAME_LSN 0/30009A0; standby replay past it t; OIDs primary gbrain=16385,
   gbrain_v048=16384 = standby; standby serves green's version 344 and stays in recovery; negative check: with replay
   paused, a second rename's LSN reads f (the check catches a lagging standby).

5. OPERATOR STEPS (ruling 5).
   - --allow-prod on every production compose call: steps 2, 11, 13, R1 (gbrainctl refuses stop/up/down without it).
   - Job-running check uses the real locks and receipts: gbrainjob's per-job DB advisory locks (classid 7271, objid
     crc32 of job:<name>: 621753650 nightly-sync, 480409263 pg-backup, 854836907 deploy-parity; 1952256129 is the
     cron's instance lock) and /state/results/<job>.json; then the cron container is stopped. Live read 2026-12-02:
     only the instance lock held; all three receipts ok. No pgrep.
   - Readbacks after each build step: index absent after 6d, valid after 8 (pg_index indisvalid/indisready), 0
     invalid indexes, pg_stat_user_tables analyzed/dead tuples after 8, census after 6f, stale after 6g and 7.
   - Merge-then-pin (README "Before the cutover" 1): M = PR #20 merge, P = the pin PR (studio + nas-fleet profiles);
     builds run from a SECOND checkout at P (NEXT); the live STACK checkout moves to P only at step 12, after the
     rename, so no `up` can start NEW against blue.
   - The nightly is re-armed at step 18, after the explicit post-cutover check (step 17). Nothing re-arms earlier.
   - New from the rehearsal: the green build's embed needs the rendered config.json in GBRAIN_HOME (what
     server/entrypoint.sh copies); without it v0.60 refuses ("This brain has no explicit embedding model", reproduced
     in 55-embed-smoke.sh). G060K mounts $STACK/secrets/config.json (present on live, listed 2026-12-02).

6. ORIGIN TWINS AND THE JULY BACKUP TABLES (ruling 6): as v2 decided. The migration reports "pages_live_origin_key
   deferred: source default has 29 duplicate-origin group(s)" (rehearsed); RUNBOOK 19 = `gbrain repair origin-twins
   --source default` preview, then apply, in the cron container after cutover. 73-schema-cleanup.sql drops the three
   2026-07-25 backup tables, embedding_runs, the zembed function and mcp_request_log.stage_timing on green; blue keeps
   them 7 days, the pre-upgrade dump and restic keep them after.

7. SCORE CONSUMERS (ruling 7). hermes-agent #660 (b2af217d) and #661 (1ad23e16) are in the live runtime tree
   (merge-base read 2026-12-02 ~20:00) and every gateway process started 17:46 PT or later, after #661 (16:34): the
   restart has happened; the runbook re-reads it on the day (0a). Remaining one-line steps (0b):
     ~/gbrain/rail_render.py:44 (Studio, untracked): the [..%] figure from r.get('fused_score', r.get('score', 0))
     hermes-home scripts/grounding.sh:114: score = ch.get("fused_score", ch.get("score", ""))
   Both still read `score` on live (grep 2026-12-02).

8. WINDOW SIZE (ruling 8). [WINDOW]

E2E (90-e2e.sh, evidence/e2e/; runbook order; capped to the live limits from W1)
[E2E_TABLE]

Live embed estimate (RUNBOOK step 7)
[ESTIMATE]

deviations: none on live. Live reads only (pg catalog, cron state, stack listing, swap status, runtime tree, gateway
start times), all read-only, listed in evidence/live-reads.txt. Rehearsal containers and databases on ace-media scratch
only; removed at the end with readback (CLEANUP). The source dump is untouched.

follow-ups:
- t85/v3 RUNBOOK step 5: green's restore rebuilds the HNSW index on the old vectors (W5, roughly 6-10 min capped) only
  for step 6d to drop it; excluding INDEX idx_chunks_embedding from the restore list (pg_restore -L) would save it, but
  src/schema.sql has CREATE INDEX IF NOT EXISTS idx_chunks_embedding, so check that apply-migrations does not rebuild it
  before adopting; not rehearsed.
- [B_FOLLOWUP]
- deploy/stack/tests/*.py still run in no CI workflow (from v2).
