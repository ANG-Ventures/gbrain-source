import { describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { load } from 'js-yaml';
import { FORK_GITHUB_HOSTED, LINUX_RUNNER_RE } from '../helpers/fork-runners.ts';

// Fork (t_85e7b5f0): these run on ubuntu-latest upstream too (no Ubicloud), so the stall guard never applied to them.
const UPSTREAM_GITHUB_HOSTED = FORK_GITHUB_HOSTED ? ['doc-deletion-guard.yml', 'eval-gates-pin.yml', 'harness-check.yml', 'production-soak-schedule.yml',
  'promote-stable.yml', 'readme-quickstart.yml', 'release.yml', 'rust-master-preserved-base.yml', 'stable-daily.yml'] : [];
// The same for single jobs of workflows whose other jobs do run on Ubicloud upstream.
const UPSTREAM_GITHUB_HOSTED_JOBS = FORK_GITHUB_HOSTED ? ['engine-pregate-nightly.yml:issue', 'rust-engine.yml:reuse-join', 'rust-engine.yml:scope'] : [];

// On the Ubicloud runners a checkout's git fetch sometimes runs for 15 to 20 minutes, against about 15 s for a healthy
// one, and no git setting bounds it. So every checkout in a workflow that runs on those runners is a pair: a first
// attempt with a wall-clock bound that may fail, then the same checkout again only when the first failed.
type Step = { id?: string; if?: string; uses?: string; with?: Record<string, unknown>; 'timeout-minutes'?: number; 'continue-on-error'?: boolean };
type Job = { 'runs-on'?: unknown; strategy?: unknown; steps?: Step[] };
type Workflow = { jobs: Record<string, Job> };
const dir = join(import.meta.dir, '../../.github/workflows');
const workflows = readdirSync(dir).filter(f => f.endsWith('.yml') && !UPSTREAM_GITHUB_HOSTED.includes(f)).sort()
  .map(file => ({ file, text: readFileSync(join(dir, file), 'utf8') }))
  .filter(({ text }) => LINUX_RUNNER_RE.test(text) && /actions\/checkout@/.test(text)) // fork: GitHub-hosted labels
  .map(({ file, text }) => ({ file, parsed: load(text) as Workflow }));
const isCheckout = (step: Step) => step.uses?.startsWith('actions/checkout@') ?? false;
const onUbicloud = (job: Job) => LINUX_RUNNER_RE.test(JSON.stringify([job['runs-on'], job.strategy])); // fork: GitHub-hosted labels

describe('a stalled checkout is bounded and tried again', () => {
  test('the scan finds the workflows that run the full suites', () => {
    expect(workflows.map(w => w.file)).toEqual(expect.arrayContaining(['e2e.yml', 'persistence-validation.yml', 'test.yml']));
  });

  test.each(workflows.map(w => [w.file, w] as const))('%s pairs every checkout with a bounded retry', (_file, w) => {
    for (const [job, spec] of Object.entries(w.parsed.jobs).filter(([job, spec]) => onUbicloud(spec) && !UPSTREAM_GITHUB_HOSTED_JOBS.includes(`${w.file}:${job}`))) {
      const steps = spec.steps ?? [];
      for (let i = 0; i < steps.length; i++) {
        const first = steps[i];
        if (!isCheckout(first)) continue;
        const where = `${w.file} job ${job} step ${i + 1}`;
        expect({ where, id: typeof first.id, continueOnError: first['continue-on-error'], bounded: (first['timeout-minutes'] ?? 0) > 0 })
          .toEqual({ where, id: 'string', continueOnError: true, bounded: true });
        const retry = steps[i + 1];
        expect({ where, retry: retry && { if: retry.if, uses: retry.uses, with: retry.with, timeout: retry['timeout-minutes'], continueOnError: retry['continue-on-error'] } })
          .toEqual({ where, retry: { if: `steps.${first.id}.outcome == 'failure'`, uses: first.uses, with: first.with, timeout: first['timeout-minutes'], continueOnError: undefined } });
        i++;
      }
    }
  });
});
