/**
 * GST-3747: `gbrain <read> --as <member>` previews exactly the personal sources that member's key reads.
 *
 * 1. Protects: under --as, another member's personal source is out of get (named and unnamed), search, query, find
 *    and --source __all__; the member's own personal source and the shared source stay; --as the owner reads
 *    everything.
 * 2. Fails when: --as shows a personal source the member's key does not read, or hides one it does.
 * 3. Existing coverage: test/access-member-personal-sources.serial.test.ts (the rest of the CLI cases and a real
 *    serve --http, whose member keys must read the same map this file expects), test/access-member-personal-sources.test.ts
 *    (in-process dispatch, PGLite and Postgres).
 * 4. Real seams: src/cli.ts as subprocesses on a keyless repo-less PGLite brain (test/helpers/personal-sources-cli.ts).
 *    Split out of the serve file because this matrix is most of the CLI calls (t_c7f4fea8). An identical CLI call
 *    (find takes no per-page argument) runs once per member and is read for every page.
 */
import { afterAll, beforeAll, describe, expect, test } from 'bun:test';
import { MEMBERS, personalBrain, seedPersonalBrain, type PersonalBrain } from './helpers/personal-sources-cli.ts';
import { OWNER_MEMBER, PERSONAL_KEYS, personalCliReads, readNames, readingExactly, type PersonalKey } from './helpers/personal-sources-fixture.ts';

let brain: PersonalBrain;

async function previewSeenBy(member: string): Promise<Record<string, PersonalKey[]>> {
  const out: Record<string, PersonalKey[]> = {};
  const ran = new Map<string, string>();
  for (const key of PERSONAL_KEYS) {
    for (const [label, args] of personalCliReads(key)) {
      const argv = [...args, '--as', member];
      const id = JSON.stringify(argv);
      if (!ran.has(id)) ran.set(id, (await brain.cli(argv)).stdout);
      (out[label] ??= []);
      if (readNames(label, ran.get(id)!, key)) out[label]!.push(key);
    }
  }
  return out;
}

beforeAll(async () => {
  brain = personalBrain();
  await seedPersonalBrain(brain, { keys: false });
}, 300_000);

afterAll(() => { brain?.cleanup(); });

describe('--as previews personal sources the way member keys read them (repo-less PGLite)', () => {
  test('--as a member reads its own personal source and never another member\'s; --as the owner reads everything', async () => {
    const seen: Record<string, Record<string, PersonalKey[]>> = {};
    for (const member of MEMBERS) seen[member] = await previewSeenBy(member);
    expect(seen['quin-example']).toEqual(readingExactly(['quin', 'team']));
    expect(seen['pat-example']).toEqual(readingExactly(['pat', 'team']));
    expect(seen[OWNER_MEMBER]).toEqual(readingExactly(PERSONAL_KEYS));
  }, 600_000);
});
