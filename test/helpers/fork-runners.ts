// Fork (t_85e7b5f0): workflows run on GitHub-hosted runners, not Ubicloud. See .github/fork-github-hosted-runners.
import { existsSync } from 'node:fs';
import { join } from 'node:path';

export const FORK_GITHUB_HOSTED = existsSync(join(import.meta.dir, '../../.github/fork-github-hosted-runners'));
/** Matches a Linux runs-on label: Ubicloud upstream, GitHub-hosted in this fork. */
export const LINUX_RUNNER_RE = FORK_GITHUB_HOSTED ? /ubuntu-latest|ubuntu-24\.04-arm/ : /ubicloud-/;
