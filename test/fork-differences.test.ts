// Fork (t_2792ed5a): docs/fork-differences.json lists every src/ file that differs from the upstream commit it names.
// Verdicts: keep = the fork wants this for good; upstream-pending = to be offered to upstream, kept until they have it;
// drop-at-next-merge = upstream's own newer code, so it stops differing at the next merge from upstream.
// After a merge from upstream, set `upstream` to the merged release and correct the rows this test names.
// test-reads-source-ok[structural]: compares file names only; the tag also puts this file in the pull-request census job.
import { expect, test } from 'bun:test';
import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

const root = join(import.meta.dir, '..');
const list = JSON.parse(readFileSync(join(root, 'docs/fork-differences.json'), 'utf8')) as {
  upstream: { tag: string; commit: string };
  differences: { path: string; reason: string; pr: string; verdict: string }[];
};
const paths = list.differences.map(d => d.path);
const git = (...args: string[]) => spawnSync('git', args, { cwd: root, encoding: 'utf8' });
const upstreamPresent = git('cat-file', '-e', `${list.upstream.commit}^{commit}`).status === 0;

test('every row has one path, a reason, a fork PR and a known verdict', () => {
  expect(list.upstream.commit).toMatch(/^[0-9a-f]{40}$/);
  expect(paths).toEqual([...new Set(paths)].sort());
  for (const d of list.differences) {
    expect(d.reason, d.path).toMatch(/\S/);
    expect(d.pr, d.path).toMatch(/^([\w-]+\/[\w-]+)?#\d+$/);
    expect(['keep', 'upstream-pending', 'drop-at-next-merge'], d.path).toContain(d.verdict);
  }
});

// Skipped when the upstream commit is not in the checkout (a shallow clone); test.yml fetches it for CI.
test.skipIf(!upstreamPresent)('the rows are exactly the src/ files that differ from upstream', () => {
  const diff = git('diff', '--name-only', '--no-renames', list.upstream.commit, 'HEAD', '--', 'src');
  expect(diff.status, diff.stderr).toBe(0);
  const differing = diff.stdout.split('\n').filter(Boolean);
  expect({
    differsWithoutRow: differing.filter(p => !paths.includes(p)),
    rowNoLongerDiffers: paths.filter(p => !differing.includes(p)),
  }).toEqual({ differsWithoutRow: [], rowNoLongerDiffers: [] });
});
