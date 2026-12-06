/**
 * GST-3747: the repo-less PGLite brain both CLI serial files read (test/access-member-personal-sources.serial.test.ts
 * and test/access-member-personal-sources-preview.serial.test.ts), set up with the documented commands: sources add,
 * access member add, access owner set, access member source add, put, and (with keys) auth create. Every CLI call is a
 * real src/cli.ts subprocess. The two files are split because each call opens PGLite (~1.5 s), and the --as preview
 * matrix alone is ~66 calls: one file holding both ran past the serial lane's 300 s per-file kill (t_c7f4fea8).
 */
import { mkdirSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { OWNER_MEMBER, PERSONAL_KEYS, PERSONAL_PAGES, personalPageText } from './personal-sources-fixture.ts';

export const CLI = join(resolve(import.meta.dir, '..', '..'), 'src', 'cli.ts');
export const MEMBERS = ['owner-example', 'pat-example', 'quin-example'] as const;

export interface PersonalBrain {
  root: string;
  tokens: Record<string, string>;
  env(): Record<string, string>;
  cli(args: string[], stdin?: string): Promise<{ stdout: string; stderr: string; exitCode: number }>;
  must(args: string[], stdin?: string): Promise<{ stdout: string; stderr: string; exitCode: number }>;
  cleanup(): void;
}

export function personalBrain(): PersonalBrain {
  const root = mkdtempSync(join(tmpdir(), 'gb-personal-sources-'));
  const home = join(root, 'home');
  mkdirSync(home, { recursive: true });
  const env = (): Record<string, string> => {
    const out: Record<string, string> = {};
    for (const [key, value] of Object.entries(process.env)) if (value !== undefined) out[key] = value;
    for (const key of ['DATABASE_URL', 'GBRAIN_DATABASE_URL', 'GBRAIN_BRAIN_ID', 'GBRAIN_SOURCE', 'OPENAI_API_KEY', 'ANTHROPIC_API_KEY', 'VOYAGE_API_KEY', 'GBRAIN_ENFORCED_MEMBER']) delete out[key];
    return { ...out, HOME: home, GBRAIN_HOME: home, GBRAIN_SELF_UPGRADE_MODE: 'off', GBRAIN_SKIP_STARTUP_HOOKS: '1', GBRAIN_SWEEP: '0' };
  };
  const cli = async (args: string[], stdin?: string) => {
    const proc = Bun.spawn(['bun', 'run', CLI, ...args], { cwd: root, env: env(), stdin: stdin === undefined ? 'ignore' : new Blob([stdin]), stdout: 'pipe', stderr: 'pipe' });
    const [stdout, stderr, exitCode] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited]);
    return { stdout, stderr, exitCode };
  };
  const must = async (args: string[], stdin?: string) => {
    const r = await cli(args, stdin);
    if (r.exitCode !== 0) throw new Error(`gbrain ${args.join(' ')} failed (${r.exitCode}):\n${r.stdout}\n${r.stderr}`);
    return r;
  };
  return { root, tokens: {}, env, cli, must, cleanup: () => rmSync(root, { recursive: true, force: true }) };
}

/** Seeds one page per personal source and the shared source; with `keys`, also mints the four member keys into `tokens`. */
export async function seedPersonalBrain(b: PersonalBrain, { keys }: { keys: boolean }): Promise<void> {
  await b.must(['init', '--pglite', '--no-embedding', '--non-interactive']);
  for (const key of PERSONAL_KEYS) await b.must(['sources', 'add', PERSONAL_PAGES[key].source]);
  for (const member of MEMBERS) await b.must(['access', 'member', 'add', member]);
  await b.must(['access', 'owner', 'set', OWNER_MEMBER]);
  for (const key of PERSONAL_KEYS) {
    const p = PERSONAL_PAGES[key];
    if (p.member) await b.must(['access', 'member', 'source', 'add', p.member, p.source]);
    await b.must(['put', p.slug, '--source-id', p.source], personalPageText(key));
  }
  if (!keys) return;
  for (const [name, member, sources] of [['owner-key', OWNER_MEMBER, null], ['pat-key', 'pat-example', null], ['quin-key', 'quin-example', null],
    ['quin-named', 'quin-example', `${PERSONAL_PAGES.team.source},${PERSONAL_PAGES.pat.source}`]] as const) {
    const r = await b.must(['auth', 'create', name, '--member', member, ...(sources ? ['--sources', sources] : [])]);
    const token = /gbrain_[A-Za-z0-9_-]+/.exec(r.stdout + r.stderr)?.[0];
    if (!token) throw new Error(`auth create ${name} printed no token`);
    b.tokens[name] = token;
  }
}
