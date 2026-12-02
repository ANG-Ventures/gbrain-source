// Fork canary (t_85e7b5f0): a parity merge must not bring Ubicloud runner labels back.
// This fork has no Ubicloud runners; a job on an ubicloud- label queues forever.
import { describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { FORK_GITHUB_HOSTED } from './helpers/fork-runners.ts';

const dir = join(import.meta.dir, '../.github/workflows');

describe('fork: GitHub-hosted runners', () => {
  test('the fork marker is present', () => {
    expect(FORK_GITHUB_HOSTED).toBe(true);
  });

  test('no workflow names an ubicloud- runner label', () => {
    const hits = readdirSync(dir).filter(f => /\.ya?ml$/.test(f)).sort()
      .flatMap(f => readFileSync(join(dir, f), 'utf8').split('\n').map((line, i) => ({ f, i: i + 1, line })))
      .filter(({ line }) => /ubicloud-standard-/.test(line) && !/^\s*#/.test(line))
      .map(({ f, i }) => `${f}:${i}`);
    expect(hits).toEqual([]);
  });
});
