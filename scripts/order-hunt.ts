#!/usr/bin/env bun
/**
 * Order hunt: run the E2E corpus in a seeded random order on one shared
 * Postgres database to catch tests that leak state into the next file (a
 * config row left at teardown, a session setting, leftover pages). Per-iteration
 * fresh databases (the stress gate, the race hunt) cannot see this class.
 *
 *   bun scripts/order-hunt.ts plan --seed N --shard K --of M
 *     prints this shard's files, one per line, in run order: the run-e2e.sh
 *     corpus shuffled by the seed, then dealt into M shards of about equal
 *     measured time. Every shard of one run must get the same N; only then do
 *     the M lists cover each file exactly once. e2e.yml passes the run id, or
 *     its order_seed input as given. To replay a shard, check out the commit of
 *     its run (the order depends on the file list and on this planner), then
 *     run `plan` with the seed, shard and shard count (`shard K/M`) from its
 *     step summary. That also replays four-shard runs, including those whose
 *     shards each logged their own seed.
 *   bun scripts/order-hunt.ts classify --order FILE --log FILE
 *     reads the ordered file list and run-e2e.sh's log, reruns each failing
 *     file alone, and reports a file that passes alone as order-dependent with
 *     the exact reproduce command. Exit 1 only for order-dependent failures; a
 *     file that also fails alone is a plain failure the other lanes report.
 *
 * Docs: docs/ci-red-runbook.md#order-hunt
 */
import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

const DOCS = 'docs/ci-red-runbook.md#order-hunt';

/** mulberry32: small, deterministic, good enough to shuffle a file list. */
export function seededRandom(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6D2B79F5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/**
 * Seconds per file for every file that takes 20 s or more: medians over the six
 * order hunts of 2026-12-24 to 12-28, corrected for each runner's speed. They
 * steer the deal only: a stale, missing or removed name costs balance, never
 * coverage. They live here, not in a CI cache, so a commit and a seed are
 * enough to replay a plan.
 */
export const SLOW_FILE_SECONDS: ReadonlyMap<string, number> = new Map([
  ['test/e2e/agent-journey-postgres.test.ts', 38],
  ['test/e2e/archive-rescope-on-shared-postgres.test.ts', 53],
  ['test/e2e/archived-source-grant-reads-postgres.test.ts', 23],
  ['test/e2e/attendance-repair-postgres.test.ts', 24],
  ['test/e2e/attendance-retrieval-postgres.test.ts', 26],
  ['test/e2e/autopilot-multi-brain.serial.test.ts', 29],
  ['test/e2e/chronicle-auto-phase-postgres.test.ts', 51],
  ['test/e2e/chronicle-long-conversation-8972-postgres.test.ts', 45],
  ['test/e2e/cjk-keyword-deadline-postgres.test.ts', 53],
  ['test/e2e/cjk-keyword-only-timeout-9936-postgres.test.ts', 52],
  ['test/e2e/cli-socket-postgres.test.ts', 40],
  ['test/e2e/connector-recovery-deadline-9968.test.ts', 56],
  ['test/e2e/connector-wave3.test.ts', 33],
  ['test/e2e/conversation-facts-budget-resume-12034-postgres.test.ts', 53],
  ['test/e2e/conversation-facts-incremental-core-postgres.test.ts', 35],
  ['test/e2e/conversation-facts-incremental-deletion-postgres.test.ts', 21],
  ['test/e2e/conversation-facts-incremental-grammar-choice-postgres.test.ts', 22],
  ['test/e2e/conversation-facts-incremental-grammar-postgres.test.ts', 31],
  ['test/e2e/conversation-facts-incremental-held-postgres.test.ts', 26],
  ['test/e2e/conversation-facts-incremental-page-change-postgres.test.ts', 23],
  ['test/e2e/conversation-facts-incremental-recovery-postgres.test.ts', 50],
  ['test/e2e/conversation-facts-managed-postgres.test.ts', 46],
  ['test/e2e/conversation-facts-property-seeds-01-02-postgres.test.ts', 45],
  ['test/e2e/conversation-facts-property-seeds-03-04-postgres.test.ts', 44],
  ['test/e2e/conversation-facts-property-seeds-05-06-postgres.test.ts', 47],
  ['test/e2e/conversation-facts-property-seeds-07-08-postgres.test.ts', 47],
  ['test/e2e/conversation-facts-property-seeds-09-10-postgres.test.ts', 48],
  ['test/e2e/conversation-facts-property-seeds-11-12-postgres.test.ts', 45],
  ['test/e2e/conversation-facts-property-seeds-13-14-postgres.test.ts', 46],
  ['test/e2e/conversation-facts-property-seeds-15-16-postgres.test.ts', 44],
  ['test/e2e/conversation-facts-property-seeds-17-18-postgres.test.ts', 41],
  ['test/e2e/conversation-facts-property-seeds-19-20-postgres.test.ts', 42],
  ['test/e2e/conversation-facts-property-seeds-21-22-postgres.test.ts', 45],
  ['test/e2e/conversation-facts-property-seeds-23-24-postgres.test.ts', 36],
  ['test/e2e/conversation-facts-property-seeds-25-26-postgres.test.ts', 45],
  ['test/e2e/conversation-facts-property-seeds-27-28-postgres.test.ts', 40],
  ['test/e2e/conversation-facts-property-seeds-29-30-postgres.test.ts', 38],
  ['test/e2e/coordinated-link-resolution-budget-gst6684-postgres.test.ts', 28],
  ['test/e2e/dangling-link-advisories-postgres.test.ts', 55],
  ['test/e2e/derivation-equivalence-postgres.test.ts', 35],
  ['test/e2e/derivation-purge-batching-postgres.test.ts', 57],
  ['test/e2e/derivation-purge-normalized-postgres.test.ts', 30],
  ['test/e2e/derivation-purge-retired-postgres.test.ts', 35],
  ['test/e2e/derivation-purge-scope-postgres.test.ts', 46],
  ['test/e2e/derivation-purge-stalls-postgres.test.ts', 58],
  ['test/e2e/doctor-entry-deadline-postgres.test.ts', 22],
  ['test/e2e/doctor-hot-checks-golden.test.ts', 35],
  ['test/e2e/doctor-remediate-dry-run-postgres.test.ts', 23],
  ['test/e2e/dream-facts-drain-no-worker-postgres.test.ts', 20],
  ['test/e2e/embedding-recovery-parity.test.ts', 26],
  ['test/e2e/engine-parity.test.ts', 36],
  ['test/e2e/evidence-delivery-leak.test.ts', 53],
  ['test/e2e/extract-atoms-acl-metadata-preservation-postgres.test.ts', 88],
  ['test/e2e/extract-db-batch-equivalence.test.ts', 27],
  ['test/e2e/extract-facts-reconcile-drain-postgres.test.ts', 26],
  ['test/e2e/extract-facts-unfenced-rows-postgres.test.ts', 21],
  ['test/e2e/f6-incremental-extraction-postgres.test.ts', 31],
  ['test/e2e/fact-provenance-antijoin-plan-11497-postgres.test.ts', 38],
  ['test/e2e/facts-slot-windows-gbra574-postgres.test.ts', 43],
  ['test/e2e/facts-temporal-history-gst4534-postgres.test.ts', 25],
  ['test/e2e/file-drift-segmented-protected-gst1555-postgres.test.ts', 23],
  ['test/e2e/fix-wave-3-integration.test.ts', 42],
  ['test/e2e/fix-wave-4-integration.test.ts', 25],
  ['test/e2e/fix-wave-4-lane-a.test.ts', 64],
  ['test/e2e/g2-fence-generations-postgres.test.ts', 25],
  ['test/e2e/g3-chronicle-generations-postgres.test.ts', 22],
  ['test/e2e/git-door-g6-publication-groups-postgres.test.ts', 29],
  ['test/e2e/google-attachments-postgres.test.ts', 46],
  ['test/e2e/google-gmail-backfill-crowded-second-10630.test.ts', 33],
  ['test/e2e/google-gmail-backfill-floor-9681.test.ts', 81],
  ['test/e2e/graduation-cli-history.test.ts', 165],
  ['test/e2e/graduation-cli-topologies.test.ts', 51],
  ['test/e2e/graduation-cli-zero-mutation-1.test.ts', 185],
  ['test/e2e/graduation-cli-zero-mutation-2.test.ts', 167],
  ['test/e2e/graduation-cli-zero-mutation-3.test.ts', 183],
  ['test/e2e/graduation-cli.test.ts', 101],
  ['test/e2e/graduation-clients-serve.test.ts', 91],
  ['test/e2e/graduation-clients.test.ts', 182],
  ['test/e2e/graduation-copy.test.ts', 121],
  ['test/e2e/graduation-crash-rollback-1.test.ts', 117],
  ['test/e2e/graduation-crash-rollback-2.test.ts', 94],
  ['test/e2e/graduation-crash-run-1.test.ts', 164],
  ['test/e2e/graduation-crash-run-2.test.ts', 155],
  ['test/e2e/graduation-crash-run-3.test.ts', 144],
  ['test/e2e/graduation-faults.test.ts', 80],
  ['test/e2e/graduation-identity-decisions.test.ts', 25],
  ['test/e2e/graduation-owner-only-marks.test.ts', 24],
  ['test/e2e/imessage-source-postgres.test.ts', 99],
  ['test/e2e/keyword-arm-bounded-scan-postgres.test.ts', 27],
  ['test/e2e/keyword-arm-ranking-postgres.test.ts', 24],
  ['test/e2e/keyword-count-gin-fence-timeout-cancel-postgres.test.ts', 33],
  ['test/e2e/large-pages-10mb.test.ts', 20],
  ['test/e2e/large-pages-export.test.ts', 285],
  ['test/e2e/legacy-facts-read-guard-postgres.test.ts', 33],
  ['test/e2e/managed-connector-job-contract.test.ts', 22],
  ['test/e2e/managed-connector-recovery.test.ts', 27],
  ['test/e2e/managed-connector-retry.test.ts', 26],
  ['test/e2e/managed-connector-routing.test.ts', 22],
  ['test/e2e/managed-extract-atoms-reuse-10886-postgres.test.ts', 50],
  ['test/e2e/managed-facts-backstop.test.ts', 38],
  ['test/e2e/managed-migration-chain-postgres.test.ts', 23],
  ['test/e2e/managed-sync-failures.test.ts', 37],
  ['test/e2e/mcp-search-transport-matrix.test.ts', 89],
  ['test/e2e/mechanical.test.ts', 90],
  ['test/e2e/migration-v221-batched-backfill-7108.test.ts', 29],
  ['test/e2e/migration-wave-budget-crash.test.ts', 40],
  ['test/e2e/migrations-v0_32_2-managed.test.ts', 49],
  ['test/e2e/origin-twins-6948.test.ts', 20],
  ['test/e2e/origin-twins-self-path-10648-postgres.test.ts', 22],
  ['test/e2e/oversize-hold-rescreen-8072-postgres.test.ts', 48],
  ['test/e2e/persistence-chaos.test.ts', 46],
  ['test/e2e/persistence-dead-owner-effect-gbra133.test.ts', 29],
  ['test/e2e/persistence-dead-owner-reclaim-6650.test.ts', 28],
  ['test/e2e/persistence-embedding-effects.test.ts', 29],
  ['test/e2e/persistence-git-coalescing-5530-postgres.test.ts', 50],
  ['test/e2e/persistence-group-deadline-postgres.test.ts', 23],
  ['test/e2e/persistence-http-liveness.test.ts', 47],
  ['test/e2e/persistence-idle-pool.test.ts', 121],
  ['test/e2e/persistence-large-manifest-50k.test.ts', 52],
  ['test/e2e/persistence-large-manifest-postgres.test.ts', 32],
  ['test/e2e/persistence-phase-liveness.test.ts', 41],
  ['test/e2e/persistence-preparation-deadline.e2e.test.ts', 39],
  ['test/e2e/persistence-preparation-lock-wait-postgres.test.ts', 20],
  ['test/e2e/persistence-request-indexes-postgres.test.ts', 80],
  ['test/e2e/persistence-skill-bundles-postgres.test.ts', 33],
  ['test/e2e/persistence-sync-options-parity.test.ts', 75],
  ['test/e2e/pglite-cli-exit.serial.test.ts', 35],
  ['test/e2e/phantom-redirect.test.ts', 32],
  ['test/e2e/pooled-pg-topology-regression.test.ts', 21],
  ['test/e2e/postgres-stuck-connection-postgres.test.ts', 22],
  ['test/e2e/projection-readiness-plan-postgres.test.ts', 43],
  ['test/e2e/reconcile-crash-unactivated.test.ts', 112],
  ['test/e2e/reconcile-crash.test.ts', 119],
  ['test/e2e/recovery-layer.test.ts', 30],
  ['test/e2e/repair-extractor-facts-postgres.test.ts', 64],
  ['test/e2e/repair-private-labels-dependents-postgres.test.ts', 62],
  ['test/e2e/rows-behind-checkpoint-8071-postgres.test.ts', 41],
  ['test/e2e/s-58-upstream-rewrite-postgres.test.ts', 21],
  ['test/e2e/s-7002-worker-consumer-postgres.test.ts', 41],
  ['test/e2e/s-autopilot-head-dispatch-postgres.test.ts', 24],
  ['test/e2e/s-classic-file-holds-postgres.test.ts', 27],
  ['test/e2e/s-sync-offpath-2b-postgres.test.ts', 47],
  ['test/e2e/schema-history-upgrade.test.ts', 26],
  ['test/e2e/schema-migration-lock-direct-pool-postgres.test.ts', 26],
  ['test/e2e/serve-http-ingest-webhook.test.ts', 30],
  ['test/e2e/serve-http-member-sweep.test.ts', 56],
  ['test/e2e/serve-http-oauth.test.ts', 20],
  ['test/e2e/shadow-checks.test.ts', 54],
  ['test/e2e/shadow-pg-capture-final.test.ts', 35],
  ['test/e2e/shadow-seal-token.test.ts', 58],
  ['test/e2e/shadow-write-compare.test.ts', 79],
  ['test/e2e/shared-skills-transports.test.ts', 25],
  ['test/e2e/sharing-contract-postgres.test.ts', 113],
  ['test/e2e/single-write-fast-path-postgres.test.ts', 40],
  ['test/e2e/source-retire-batched-postgres.test.ts', 66],
  ['test/e2e/stored-root-followups-7646-postgres.test.ts', 22],
  ['test/e2e/supervisor-stop-drain-5062.test.ts', 33],
  ['test/e2e/sync-code-history-9771-postgres.test.ts', 24],
  ['test/e2e/sync-delegation-under-serve.serial.test.ts', 23],
  ['test/e2e/sync-entry-faults-6712-postgres.test.ts', 27],
  ['test/e2e/sync-legacy-sweep-gbra108-postgres.test.ts', 23],
  ['test/e2e/sync-pass-carried-6712-postgres.test.ts', 22],
  ['test/e2e/sync-pass-fold-6712-postgres.test.ts', 23],
  ['test/e2e/sync-pass-moving-head-gst3534-postgres.test.ts', 58],
  ['test/e2e/sync-pass-moving-head-gst3534-unsettled-postgres.test.ts', 56],
  ['test/e2e/sync-pass-narrow-6712-postgres.test.ts', 48],
  ['test/e2e/sync-pass-writeback-fold-6712-postgres.test.ts', 32],
  ['test/e2e/sync-relative-anchor-readers-7630-postgres.test.ts', 24],
  ['test/e2e/sync-relative-anchor-refusal-7630-postgres.test.ts', 26],
  ['test/e2e/sync-relative-anchor-sources-doctor-7630-postgres.test.ts', 22],
  ['test/e2e/synopsis-segment-hash-postgres.test.ts', 31],
  ['test/e2e/terminal-failures-large-intents-8729-postgres.test.ts', 23],
  ['test/e2e/thin-client.test.ts', 22],
  ['test/e2e/timeline-retract-version-scan-postgres.test.ts', 44],
  ['test/e2e/title-any-word-retry-postgres.test.ts', 22],
  ['test/e2e/title-arm-postgres.test.ts', 32],
  ['test/e2e/trust-release-fence-postgres.test.ts', 28],
  ['test/e2e/trust-release-preview-binding-postgres.test.ts', 33],
  ['test/e2e/typed-preparation-reads-guard-postgres.test.ts', 53],
  ['test/e2e/unbound-source-postgres.test.ts', 36],
  ['test/e2e/unsupported-embedding-identity-postgres.test.ts', 58],
  ['test/e2e/upload-transport.test.ts', 69],
  ['test/e2e/vector-candidate-safety-postgres.test.ts', 29],
  ['test/e2e/vector-index-walk-plan-postgres.test.ts', 35],
  ['test/e2e/vector-plan-real-column-postgres.test.ts', 29],
  ['test/e2e/vector-scope-recall-postgres.test.ts', 22],
  ['test/e2e/w5-persistence-postgres.test.ts', 48],
  ['test/e2e/wanted-links-postgres.test.ts', 30],
  ['test/e2e/withdrawal-bounded-safety-postgres.test.ts', 28],
  ['test/e2e/withdrawn-detail-postgres.test.ts', 20],
  ['test/e2e/worker-configuration-release.test.ts', 36],
  ['test/e2e/worktree-refresh-postgres.test.ts', 78],
  ['test/e2e/worktree-refresh-recovery-postgres.test.ts', 74],
  ['test/e2e/worktree-refresh-settle-matrix-postgres.test.ts', 22],
  ['test/e2e/worktree-refresh-unmoved-matrix-postgres.test.ts', 23],
  ['test/e2e/write-attribution-postgres.test.ts', 42],
  ['test/e2e/write-attribution-timeline-10k-postgres.test.ts', 27],
  ['test/e2e/write-contract-conformance.test.ts', 47],
]);

/** Mean seconds of the files not listed above. */
export const OTHER_FILE_SECONDS = 6;

export function planShard(files: readonly string[], seed: number, shard: number, of: number): string[] {
  const order = [...files].sort();
  const random = seededRandom(seed);
  for (let i = order.length - 1; i > 0; i--) {
    const j = Math.floor(random() * (i + 1));
    [order[i], order[j]] = [order[j]!, order[i]!];
  }
  // Each file goes to the shard with the least time so far. The slow files go first, in shuffled
  // order, so any two can still meet in one shard; the many short files then even out the rest.
  const load = new Array<number>(of).fill(0);
  const mine = new Set<string>();
  for (const f of [...order.filter(f => SLOW_FILE_SECONDS.has(f)), ...order.filter(f => !SLOW_FILE_SECONDS.has(f))]) {
    const k = load.indexOf(Math.min(...load));
    load[k]! += SLOW_FILE_SECONDS.get(f) ?? OTHER_FILE_SECONDS;
    if (k === shard - 1) mine.add(f);
  }
  return order.filter(f => mine.has(f));
}

/** The `Failing files:` block run-e2e.sh prints, as basenames. */
export function failingFiles(log: string): string[] {
  const start = log.lastIndexOf('\nFailing files:\n');
  if (start < 0) return [];
  const out: string[] = [];
  for (const line of log.slice(start + '\nFailing files:\n'.length).split('\n')) {
    const m = /^ {2}- (\S+)$/.exec(line);
    if (!m) break;
    out.push(m[1]!);
  }
  return out;
}

export function reproduceCommand(order: readonly string[], file: string): string {
  const idx = order.indexOf(file);
  return `bash scripts/run-e2e.sh ${order.slice(0, idx + 1).join(' ')}`;
}

function arg(argv: string[], name: string): string {
  const i = argv.indexOf(name);
  const v = i >= 0 ? argv[i + 1] : undefined;
  if (!v) throw new Error(`missing ${name}`);
  return v;
}

function positiveInt(value: string, name: string): number {
  const n = Number(value);
  if (!Number.isInteger(n) || n < 0) throw new Error(`${name} must be a non-negative integer, got ${value}`);
  return n;
}

function plan(argv: string[]): number {
  const seed = positiveInt(arg(argv, '--seed'), '--seed');
  const of = positiveInt(arg(argv, '--of'), '--of');
  const shard = positiveInt(arg(argv, '--shard'), '--shard');
  if (of < 1 || shard < 1 || shard > of) throw new Error(`--shard must be 1..${of}`);
  // run-e2e.sh reads SHARD (N/M) to pick a weighted slice; the hunt wants the whole corpus.
  const { SHARD: _shard, ...env } = process.env;
  const listed = spawnSync('bash', ['scripts/run-e2e.sh', '--dry-run-list'], { encoding: 'utf8', env });
  if (listed.status !== 0) throw new Error(`run-e2e.sh --dry-run-list failed: ${listed.stderr.trim()}`);
  const files = listed.stdout.split('\n').filter(Boolean);
  for (const f of planShard(files, seed, shard, of)) console.log(f);
  return 0;
}

function classify(argv: string[]): number {
  const order = readFileSync(arg(argv, '--order'), 'utf8').split('\n').filter(Boolean);
  const failing = failingFiles(readFileSync(arg(argv, '--log'), 'utf8'));
  let orderDependent = 0;
  for (const name of failing) {
    const file = order.find(f => f.endsWith(`/${name}`) || f === name);
    if (!file) { console.log(`::warning title=order hunt::${name} failed but is not in this shard's order list; read the run-e2e.sh log. Docs: ${DOCS}`); continue; }
    const { SHARD: _shard, ...env } = process.env;
    const alone = spawnSync('bash', ['scripts/run-e2e.sh', file], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], env });
    if (alone.status === 0) {
      orderDependent++;
      console.log(`::error file=${file},title=order-dependent test::${file} fails after the files before it in this order but passes alone, so an earlier file leaks state into it. Why: a test that leaves a config row, setting or rows behind breaks the next file on a shared database. Reproduce: ${reproduceCommand(order, file)} (then bisect the files before it). Fix the leaking file's teardown, not this file. Docs: ${DOCS}`);
    } else {
      console.log(`::warning file=${file},title=order hunt::${file} also fails on its own, so it is not an order leak; the full E2E lanes report it. Reproduce: bash scripts/run-e2e.sh ${file}. Docs: ${DOCS}`);
    }
  }
  if (!failing.length) console.log('order hunt: no failing files in this order.');
  return orderDependent ? 1 : 0;
}

if (import.meta.main) {
  const [cmd, ...rest] = process.argv.slice(2);
  try {
    process.exit(cmd === 'plan' ? plan(rest) : cmd === 'classify' ? classify(rest) : (console.error('usage: bun scripts/order-hunt.ts plan --seed N --shard K --of M | classify --order FILE --log FILE'), 2));
  } catch (e) {
    console.error(`order-hunt: ${(e as Error).message}. Docs: ${DOCS}`);
    process.exit(2);
  }
}
