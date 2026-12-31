import { describe, expect, test } from 'bun:test';
import { chmodSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { load } from 'js-yaml';
import { failingFiles, OTHER_FILE_SECONDS, planShard, reproduceCommand, SLOW_FILE_SECONDS } from '../../scripts/order-hunt.ts';

const REPO = join(import.meta.dir, '../..');

const files = Array.from({ length: 40 }, (_, i) => `test/e2e/f${String(i).padStart(2, '0')}.test.ts`);

describe('order hunt plan', () => {
  test('shards partition the corpus exactly once, deterministically per seed', () => {
    const shards = [1, 2, 3, 4, 5].map(k => planShard(files, 7, k, 5));
    expect(shards.flat().sort()).toEqual([...files].sort());
    expect(new Set(shards.flat()).size).toBe(files.length);
    expect(planShard(files, 7, 2, 5)).toEqual(shards[1]);
    expect(planShard([...files].reverse(), 7, 2, 5)).toEqual(shards[1]);
  });

  test('a different seed gives a different order', () => {
    expect(planShard(files, 1, 1, 1)).not.toEqual(planShard(files, 2, 1, 1));
    expect(planShard(files, 1, 1, 1)).not.toEqual([...files].sort());
  });
});

describe('order hunt balance', () => {
  const SLOW = [...SLOW_FILE_SECONDS.keys()];
  const seconds = (shard: string[]) => shard.reduce((sum, f) => sum + (SLOW_FILE_SECONDS.get(f) ?? OTHER_FILE_SECONDS), 0);
  const plan = (corpus: string[], seed: number, of = 5) => Array.from({ length: of }, (_, k) => planShard(corpus, seed, k + 1, of));
  // The size of the real corpus: 1112 files.
  const corpus = [...SLOW, ...Array.from({ length: 1112 - SLOW.length }, (_, i) => `test/e2e/short-${i}.test.ts`)];

  // Seed 52283133169 is the 2026-12-28 nightly: dealt by count, shard 4 got the most
  // measured time and the 75-minute timeout cut it.
  test('every shard gets the same measured time, to within one short file', () => {
    for (const seed of [52283133169, ...Array.from({ length: 50 }, (_, i) => i + 1)]) {
      const load = plan(corpus, seed).map(seconds);
      expect(Math.max(...load) - Math.min(...load), `seed ${seed}: ${load}`).toBeLessThanOrEqual(OTHER_FILE_SECONDS);
    }
  });

  test('any corpus, seed and shard count is covered exactly once, in the shuffled order', () => {
    for (let seed = 0; seed < 300; seed++) {
      const of = 1 + (seed % 7);
      const some = [...SLOW.slice(seed % 11, (seed * 7) % 60), ...files.slice(0, (seed * 13) % 41)];
      const whole = planShard(some, seed, 1, 1);
      const shards = plan(some, seed, of);
      expect(shards.flat().sort()).toEqual([...some].sort());
      for (const s of shards) expect(s).toEqual(whole.filter(f => s.includes(f)));
    }
  });

  test('slow files keep a random place in the run order and random shard mates', () => {
    const slowest = [...SLOW].sort((a, b) => SLOW_FILE_SECONDS.get(b)! - SLOW_FILE_SECONDS.get(a)!).slice(0, 8);
    const plans = Array.from({ length: 400 }, (_, i) => plan(corpus, i + 1));
    expect(plans.flat().some(s => !SLOW_FILE_SECONDS.has(s[0]!))).toBe(true);
    for (const a of slowest) for (const b of slowest) {
      if (a === b) continue;
      // a runs before b in one shard on about one seed in ten, so a leak from a into b stays findable.
      const before = plans.filter(p => p.some(s => s.includes(a) && s.indexOf(a) < s.indexOf(b))).length;
      expect(before, `${a} before ${b}`).toBeGreaterThan(400 / 20);
    }
  });
});

/** Runs e2e.yml's own "Plan this shard's order" step once per matrix shard, as the runner would. */
describe('order hunt workflow wiring', () => {
  type Step = { name?: string; run?: string; env?: Record<string, string> };
  type Job = { strategy: { matrix: { shard: number[] } }; steps: Step[] };
  const job = (load(readFileSync(join(REPO, '.github/workflows/e2e.yml'), 'utf8')) as { jobs: Record<string, Job> }).jobs['order-hunt']!;
  const step = job.steps.find(s => s.name === "Plan this shard's order")!;
  const BEFORE_MIDNIGHT = Date.UTC(2026, 11, 27, 23, 59, 59) / 1000;

  /** `${{ a || b }}` over the given context, the only expression form the step uses. */
  const evaluate = (value: string, context: Record<string, string>) =>
    value.replace(/\$\{\{(.*?)\}\}/g, (_, e: string) => e.split('||').map(k => context[k.trim()] ?? '').find(Boolean) ?? '');

  function planRun(cwd: string, context: Record<string, string>, SHARD?: string): string[][] {
    const tmp = mkdtempSync(join(tmpdir(), 'order-hunt-'));
    try {
      // Shards 3 to 5 start two seconds later, on the next UTC day.
      writeFileSync(join(tmp, 'date'), '#!/bin/sh\necho "$FAKE_NOW"\n');
      chmodSync(join(tmp, 'date'), 0o755);
      const { SHARD: _shard, ...inherited } = process.env;
      const { shard: matrix } = job.strategy.matrix;
      const orders = matrix.map(shard => {
        const env = Object.fromEntries(Object.entries(step.env!).map(([k, v]) => [k, evaluate(v, { ...context, 'matrix.shard': String(shard) })]));
        const r = spawnSync('bash', ['-eo', 'pipefail', '-c', step.run!], {
          cwd, encoding: 'utf8',
          env: {
            ...inherited, ...(SHARD ? { SHARD } : {}), ...env, RUNNER_TEMP: tmp, GITHUB_STEP_SUMMARY: join(tmp, 'summary.md'),
            FAKE_NOW: String(BEFORE_MIDNIGHT + (shard > 2 ? 2 : 0)), PATH: `${tmp}:${dirname(process.execPath)}:${process.env.PATH}`,
          },
        });
        expect(r.status, r.stdout + r.stderr).toBe(0);
        return readFileSync(join(tmp, 'order.txt'), 'utf8').split('\n').filter(Boolean);
      });
      const seed = context['inputs.order_seed'] || context['github.run_id'];
      expect(readFileSync(join(tmp, 'summary.md'), 'utf8').trimEnd().split('\n'))
        .toEqual(orders.map((o, i) => `order hunt: seed ${seed}, shard ${matrix[i]}/${matrix.length}, ${o.length} files`));
      return orders;
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
  }

  function corpusOf(cwd: string): string[] {
    const { SHARD: _shard, ...env } = process.env;
    const listed = spawnSync('bash', ['scripts/run-e2e.sh', '--dry-run-list'], { cwd, env, encoding: 'utf8' });
    expect(listed.status, listed.stderr).toBe(0);
    return listed.stdout.split('\n').filter(Boolean).sort();
  }

  test('a nightly run that crosses midnight UTC plans every E2E file exactly once', () => {
    const shards = planRun(REPO, { 'github.run_id': '52100070985' });
    expect(job.strategy.matrix.shard).toEqual([1, 2, 3, 4, 5]);
    expect(shards.flat().length).toBeGreaterThan(100);
    expect(shards.flat().sort()).toEqual(corpusOf(REPO));
    // An inherited SHARD must not cut the plan to run-e2e.sh's own slice.
    expect(planRun(REPO, { 'github.run_id': '52100070985' }, '2/3')).toEqual(shards);
  });

  test('a corpus that does not divide by five is still covered exactly once, by seed', () => {
    const root = mkdtempSync(join(tmpdir(), 'order-hunt-corpus-'));
    try {
      mkdirSync(join(root, 'test/e2e'), { recursive: true });
      cpSync(join(REPO, 'scripts/lib'), join(root, 'scripts/lib'), { recursive: true });
      for (const f of ['order-hunt.ts', 'run-e2e.sh', 'e2e-live-key-only.txt']) cpSync(join(REPO, 'scripts', f), join(root, 'scripts', f));
      for (const f of [...files.slice(0, 13), ...[...SLOW_FILE_SECONDS.keys()].slice(0, 5)]) writeFileSync(join(root, f), '');
      const corpus = corpusOf(root);
      expect(corpus).toHaveLength(19); // 13 + 5 + run-e2e.sh's own phantom-redirect entry

      const dispatch = (order_seed: string, run_id: string) => planRun(root, { 'inputs.order_seed': order_seed, 'github.run_id': run_id });
      const seeded = dispatch('83257', '1');
      expect(seeded.flat().sort()).toEqual(corpus);
      expect(seeded).toEqual([1, 2, 3, 4, 5].map(k => planShard(corpus, 83257, k, 5)));
      expect(dispatch('83257', '2')).toEqual(seeded);

      const unseeded = dispatch('', '1');
      expect(unseeded.flat().sort()).toEqual(corpus);
      expect(dispatch('', '2')).not.toEqual(unseeded);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});

describe('order hunt classify helpers', () => {
  test('reads run-e2e.sh failing-file block', () => {
    const log = 'noise\n\nFailing files:\n  - a.test.ts\n  - b.test.ts\n\ntrailer\n';
    expect(failingFiles(log)).toEqual(['a.test.ts', 'b.test.ts']);
    expect(failingFiles('all green\n')).toEqual([]);
  });

  test('the reproduce command replays the exact order up to the failing file', () => {
    expect(reproduceCommand(['test/e2e/x.test.ts', 'test/e2e/y.test.ts', 'test/e2e/z.test.ts'], 'test/e2e/y.test.ts'))
      .toBe('bash scripts/run-e2e.sh test/e2e/x.test.ts test/e2e/y.test.ts');
  });
});
