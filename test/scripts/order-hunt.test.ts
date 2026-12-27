import { describe, expect, test } from 'bun:test';
import { chmodSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { load } from 'js-yaml';
import { failingFiles, planShard, reproduceCommand, SLOW_FILES } from '../../scripts/order-hunt.ts';

const REPO = join(import.meta.dir, '../..');

const files = Array.from({ length: 40 }, (_, i) => `test/e2e/f${String(i).padStart(2, '0')}.test.ts`);

describe('order hunt plan', () => {
  test('shards partition the corpus exactly once, deterministically per seed', () => {
    const shards = [1, 2, 3, 4].map(k => planShard(files, 7, k, 4));
    expect(shards.flat().sort()).toEqual([...files].sort());
    expect(new Set(shards.flat()).size).toBe(files.length);
    expect(planShard(files, 7, 2, 4)).toEqual(shards[1]);
    expect(planShard([...files].reverse(), 7, 2, 4)).toEqual(shards[1]);
  });

  test('a different seed gives a different order', () => {
    expect(planShard(files, 1, 1, 1)).not.toEqual(planShard(files, 2, 1, 1));
    expect(planShard(files, 1, 1, 1)).not.toEqual([...files].sort());
  });
});

describe('order hunt slow files', () => {
  const corpus = [...files, ...SLOW_FILES];
  const plan = (seed: number) => [1, 2, 3, 4].map(k => planShard(corpus, seed, k, 4));

  test('are spread evenly, and the shards still partition the corpus', () => {
    for (let seed = 1; seed <= 50; seed++) {
      const shards = plan(seed);
      expect(shards.map(s => s.filter(f => SLOW_FILES.has(f)).length)).toEqual([5, 5, 5, 5]);
      expect(shards.flat().sort()).toEqual([...corpus].sort());
    }
  });

  test('keep a random place in the run order and random shard mates', () => {
    const [a, b] = [...SLOW_FILES] as [string, string];
    const shards = Array.from({ length: 50 }, (_, i) => plan(i + 1)).flat();
    expect(shards.some(s => !SLOW_FILES.has(s[0]!))).toBe(true);
    expect(shards.some(s => s.includes(a) && s.indexOf(a) < s.indexOf(b))).toBe(true);
    expect(shards.some(s => s.includes(b) && s.indexOf(b) < s.indexOf(a))).toBe(true);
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

  function planRun(cwd: string, context: Record<string, string>): string[][] {
    const tmp = mkdtempSync(join(tmpdir(), 'order-hunt-'));
    try {
      // Shards 3 and 4 start two seconds later, on the next UTC day.
      writeFileSync(join(tmp, 'date'), '#!/bin/sh\necho "$FAKE_NOW"\n');
      chmodSync(join(tmp, 'date'), 0o755);
      return job.strategy.matrix.shard.map(shard => {
        const env = Object.fromEntries(Object.entries(step.env!).map(([k, v]) => [k, evaluate(v, { ...context, 'matrix.shard': String(shard) })]));
        const r = spawnSync('bash', ['-eo', 'pipefail', '-c', step.run!], {
          cwd, encoding: 'utf8',
          env: {
            ...process.env, ...env, RUNNER_TEMP: tmp, GITHUB_STEP_SUMMARY: join(tmp, 'summary.md'),
            FAKE_NOW: String(BEFORE_MIDNIGHT + (shard > 2 ? 2 : 0)), PATH: `${tmp}:${dirname(process.execPath)}:${process.env.PATH}`,
          },
        });
        expect(r.status, r.stdout + r.stderr).toBe(0);
        return readFileSync(join(tmp, 'order.txt'), 'utf8').split('\n').filter(Boolean);
      });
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
    expect(shards).toHaveLength(4);
    expect(shards.flat().length).toBeGreaterThan(100);
    expect(shards.flat().sort()).toEqual(corpusOf(REPO));
  });

  test('a corpus that does not divide by four is still covered exactly once, by seed', () => {
    const root = mkdtempSync(join(tmpdir(), 'order-hunt-corpus-'));
    try {
      mkdirSync(join(root, 'test/e2e'), { recursive: true });
      cpSync(join(REPO, 'scripts/lib'), join(root, 'scripts/lib'), { recursive: true });
      for (const f of ['order-hunt.ts', 'run-e2e.sh', 'e2e-live-key-only.txt']) cpSync(join(REPO, 'scripts', f), join(root, 'scripts', f));
      for (const f of [...files.slice(0, 13), ...[...SLOW_FILES].slice(0, 5)]) writeFileSync(join(root, f), '');
      const corpus = corpusOf(root);
      expect(corpus).toHaveLength(19); // 13 + 5 + run-e2e.sh's own phantom-redirect entry

      const dispatch = (order_seed: string, run_id: string) => planRun(root, { 'inputs.order_seed': order_seed, 'github.run_id': run_id });
      const seeded = dispatch('83257', '1');
      expect(seeded.map(s => s.length)).toEqual([5, 5, 5, 4]);
      expect(seeded.flat().sort()).toEqual(corpus);
      expect(seeded).toEqual([1, 2, 3, 4].map(k => planShard(corpus, 83257, k, 4)));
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
