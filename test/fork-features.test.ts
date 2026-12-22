// Fork canaries (ANG-Ventures/gbrain-source, t_85e7b5f0). Each test guards one fork feature that upstream
// garrytan/gbrain does not carry, so a later parity merge cannot drop it silently. The per-caller search budget and
// lexical cap is guarded by test/search-caller-budget.serial.test.ts.
import { describe, expect, test } from 'bun:test';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { rankOpenAIChatModels } from '../src/core/ai/openai-latest.ts';
import { CANONICAL_PRICING } from '../src/core/model-pricing.ts';
import { FORK_GITHUB_HOSTED } from './helpers/fork-runners.ts';

const root = join(import.meta.dir, '..');
const read = (p: string) => readFileSync(join(root, p), 'utf8');

describe('fork: GitHub-hosted runners (no Ubicloud account)', () => {
  test('the fork marker is present', () => {
    expect(FORK_GITHUB_HOSTED).toBe(true);
  });

  test('no workflow names an ubicloud- runner label (a job on one queues forever here)', () => {
    const dir = join(root, '.github/workflows');
    const hits = readdirSync(dir).filter(f => /\.ya?ml$/.test(f)).sort()
      .flatMap(f => readFileSync(join(dir, f), 'utf8').split('\n').map((line, i) => ({ f, i: i + 1, line })))
      .filter(({ line }) => /ubicloud-standard-/.test(line) && !/^\s*#/.test(line))
      .map(({ f, i }) => `${f}:${i}`);
    expect(hits).toEqual([]);
  });
});

describe('fork: model pricing', () => {
  test('gpt-6.1-terra stays priced (the fleet Terra slot, t_527a3fd3; upstream carries the row since v0.60.879.0)', () => {
    expect(CANONICAL_PRICING['openai:gpt-6.1-terra']).toMatchObject({ input: 1.0, output: 5.0 });
  });

  // Upstream excludes gpt-6.1-terra from tier discovery (METERED_ONLY), which moves every routine tier to gpt-6.2-sol.
  test('gpt-6.1-terra is a routine tier pick, not metered-only (t_a1eba3c0)', () => {
    const { tiers } = rankOpenAIChatModels(['gpt-6.2-sol', 'gpt-6.1-sol', 'gpt-6.1-terra']);
    expect(tiers).toMatchObject({ reasoning: 'openai:gpt-6.1-terra' });
  });
});

describe('fork: deploy stack and fleet config', () => {
  test('the live stack, standby and swap tooling are present', () => {
    for (const p of ['deploy/stack/docker-compose.yaml', 'deploy/stack/docker-compose.studio.yaml', 'deploy/stack/docker-compose.standby.yaml',
      'deploy/stack/STANDBY.md', 'deploy/stack/gbrainctl', 'deploy/stack/gbrain_standby.py', 'deploy/stack/gbrain_swap.py',
      'deploy/stack/site/hosts/studio.toml', 'deploy/stack/site/hosts/nas-fleet.toml', 'deploy/stack/cron/jobs/nightly-sync.sh',
      'deploy/stack/cron/jobs/pg-backup.sh', 'deploy/stack/server/Dockerfile', 'deploy/stack/server/entrypoint.sh',
      'config/operator-approvers.json', 'config/prism-always-review.txt']) expect({ p, present: existsSync(join(root, p)) }).toEqual({ p, present: true });
  });

  test('the server image meets the package.json bun floor', () => {
    const floor = /"bun":\s*">=([0-9.]+)"/.exec(read('package.json'))![1]!;
    const image = /ARG BUN_IMAGE=oven\/bun:([0-9.]+)-/.exec(read('deploy/stack/server/Dockerfile'))![1]!;
    const n = (v: string) => v.split('.').map(Number).reduce((a, x) => a * 1000 + x, 0);
    expect(n(image)).toBeGreaterThanOrEqual(n(floor));
  });

  test('the server names sslmode on its compose-network DATABASE_URL (v0.60 refuses a non-local host without it)', () => {
    expect(read('deploy/stack/server/entrypoint.sh')).toMatch(/DATABASE_URL="postgresql:\/\/[^"]*\?sslmode=\$\{GBRAIN_PG_SSLMODE:-disable\}"/);
  });
});
