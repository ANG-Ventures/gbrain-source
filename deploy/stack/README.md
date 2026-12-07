# gbrain stack: the whole of gbrain from containers (card t_ab2fcba3)

One compose project per host runs everything that used to be launchd jobs, hermes-home cron rows and a hand-run
container on the Mac Studio:

| was (2026-11-20) | is (service) | image |
|---|---|---|
| `ai.gbrain.serve` (launchd, `bun ~/gbrain/app/src/cli.ts serve` from a live checkout) | `server` | `gbrain-server:<sha12>-<arch>` built from a commit |
| `ai.gbrain.rerank-proxy` (launchd, `~/gbrain/rerank-failover-proxy.py`) | `rerank-proxy` | `gbrain-rerank:<sha12>-<arch>` |
| `ai.gbrain.rerank-tunnel` (launchd, `~/.hermes/scripts/gbrain-rerank-tunnel.sh`) | `rerank-tunnel` (profile `tunnel`) | same rerank image |
| `gbrain-pg` (`docker run` by hand, 2026-07-09) | `postgres` (container name still `gbrain-pg`, same volume) | `pgvector/pgvector:pg16@sha256:1d53...` |
| cron rows gbrain-nightly-sync, gbrain-pg-backup, gbrain-deploy-parity | `cron` (supercronic + `gbrainjob`) | `gbrain-cron:<sha12>-<arch>` |

Ports, container name, data volume, restic repo/tags/host and the backup success stamp stay what they were, so no
caller changes: mem0 prefetch and `rail.sh` keep `127.0.0.1:8199`, the launcher CLI and the off-host restore drill
keep `127.0.0.1:5433`, `gbrain-restore-drill.sh` keeps finding `gbrain-pg` snapshots.

Files (mem0-selfhost-deploy's shapes, read its `bin/mem0ctl`, `hosts/*.toml`, `scripts/prod_recreate.sh`):

* `gbrainctl` render / compose / up / down / build / status. stdlib python >= 3.11 (`python3.14 ./gbrainctl` on
  the Studio; the login `python3` there may be Xcode's 3.9). On project `gbrain`, `up`, `down` and every `compose`
  subcommand except the read-only ones (ps, config, logs, images, top, port, ls, version) need `--allow-prod`.
* All three images run as one non-root user, `hosts/<h>.toml` `stack_uid:stack_gid` (Studio 502:20: the owner of
  `~/gbrain/brain` and the user who renders the 0600 secrets), baked in by `gbrainctl build`. Nothing in the stack
  starts as root except the upstream postgres image. The cron's `<gbrain_home>/.gbrain` is a tmpfs owned by that uid.
* `env.schema.toml` every `.env` key and every secret FILE, with the name of its secret. `site/` this install's
  values, always the checkout's own (no flag or env variable picks another): `site/hosts/<name>.toml` the only place
  a host IP, port or path lives; `site/site.toml` the values every host shares (nightly commit author, import roots);
  `site/secrets.toml` where each named secret lives in the secret store. `stack/.env` and `secrets/*` are build
  outputs (0600, gitignored).
* `docker-compose.yaml` + `docker-compose.studio.yaml` (arm64, limits = the live container's) +
  `docker-compose.proof.yaml` (the side-by-side proof only).
* `server/`, `rerank/`, `cron/` the three images. `cron/jobs/*.sh` are container ports of the hermes-home scripts
  (each header says what changed); `cron/lib/ingest-chunked.sh` and `rerank/proxy.py` are copies of the
  ANG-Ventures/gbrain files with only the host couplings made configurable.
* `gbrain-stack-watch` the host-side monitor (docker + GitHub checks the containers cannot do; pages on failed job
  results, the rerank fallback, DeepInfra 401/402 and a stopped rerank-tunnel; once per episode, open findings kept in
  `<receipts_dir>/stack-watch-state.json`). `tests/test_stack.py` the static contract.
* `STANDBY.md` the warm standby on nas-fleet (`gbrainctl standby`) and the one swap command (`gbrainctl swap`), card
  t_dd1e1edb: `hosts/nas-fleet.toml`, `docker-compose.{standby,nas-fleet}.yaml`, `standby/` (primary-enable.sh, the
  drill), `tests/test_standby.py`.

### A checkout across the hosts/ to site/ move (refactor 4.1)

The host profiles moved from `deploy/stack/hosts/` to `deploy/stack/site/hosts/` (PR 52). When a deploy checkout
moves across that commit, in either direction, run the checkout with `--no-overwrite-ignore`. A plain checkout
overwrites an IGNORED file (a local exclude, a global excludes file) at a path the other commit tracks, without a
word; with the flag git refuses and names the file. Read-only preflight first; it must print nothing:

```
git status --porcelain --ignored -- deploy/stack/hosts deploy/stack/site
git checkout --no-overwrite-ignore --detach <sha>
```

A profile file left behind in the old `deploy/stack/hosts/` is read by no loader: every `--host <name>` resolves
under `site/hosts/` (gbrainctl, standby, swap, cutover, rollback, the drill collision check, gbrain-stack-watch;
`tests/test_stack.py::test_no_loader_reads_a_profile_left_in_the_old_hosts_dir`). But `--host-file` still loads
whatever path it is given, and that file may be the only copy of a local profile: do not delete it. Move it out of
the checkout (outside `deploy/stack/hosts` and `deploy/stack/site`), repoint every `--host-file` use at the new path,
and only then run the checkout.

## Operating

```
cd <stack_dir>                                    # hosts/<h>.toml stack_dir: a checkout of this repo, deploy/stack
python3.14 ./gbrainctl build  --host studio       # three images from a CLEAN worktree at the pinned revision
python3.14 ./gbrainctl render --host studio       # .env + secrets/* from 1P (6 op-cached-read refs)
python3.14 ./gbrainctl up     --host studio --allow-prod
python3.14 ./gbrainctl status --host studio       # every container's revision label vs the pin
python3.14 ./gbrainctl compose --host studio -- logs --tail 50 server
docker exec -u 502:20 gbrain-cron-1 gbrainjob show            # latest result line per job
docker exec -u 502:20 gbrain-cron-1 gbrainjob run nightly-sync   # run a job now
```

`upkeep` (t_83265297) runs `gbrain maintain --unattended --runner cron` every hour except 03:00-04:59; a tick
that is not due exits in seconds, so a round runs once a day. The serve's own idle upkeep needs a 10 min tick with no
POST /mcp, and the agents' recall calls /mcp about every 20 s, so it never ran here. Runner `cron` steps around
upstream's one owned-by-serve gate (runner `schedule` exits while a serve owns the brain) and nothing else.

What a round runs and may write (src/core/maintenance/run.ts and src/core/cycle/phase-table.ts at this revision;
soft deletes and page rewrites are real):

| item | phase | writes |
|---|---|---|
| global | unindexed_files | op_checkpoints rows scheduling unindexed committed files for the next sync |
| global | resolve_symbol_edges | code-edge metadata on chunks |
| global | orphans | nothing (report) |
| global | bookkeeping_gc | DELETES bookkeeping rows and files past retention; never a page |
| per source | lint | page repairs through the maintenance coordinator (needs local_path) |
| per source | backlinks | nothing (audit; needs local_path) |
| per source | sync | imports the source checkout: page writes and soft deletes (needs local_path) |
| per source | extract | link and timeline rows |
| per source | extract_facts | facts rows (their embedding waits for the embed step) |
| per source | recompute_emotional_weight | the derived emotional_weight column on pages |
| per source | consolidate | consolidated takes, facts and pages |
| per source | schema-suggest | suggestion rows |
| global | transcript_archive | NOT run: the job holds `transcripts.archive.enabled` at false (below) |
| global | embed | the one metered step: embedding calls, under maintenance.embed_daily_usd per UTC day |

Held on a keyed brain: fence_repair, content_repair. Never: the page purge, a chat-model or paid phase.

Limit: on a MANAGED brain a consolidation can queue embedding effects that the upkeep cap does not see
(src/core/maintenance/prepared-maintenance.ts:844-851). Our brain is unmanaged, so this does not apply here; a managed
install must not read the cap as covering that spend.

The conversation archive is not upkeep on our install: on a personal single-user brain it would create a
`conversations` source that unqualified searches read, write five `transcripts.archive.*` config rows, and an empty
backfill marks history done for good. `maintain` has no flag that leaves one item out, so the job holds the archive's
own switch off: before a round it sets `transcripts.archive.enabled` to `false` (site value
`upkeep_transcripts_archive`, `GBRAIN_UPKEEP_TRANSCRIPTS_ARCHIVE`, which must be `off`; any other value is refused as
`archive_site_value_not_off`) and refuses `archive_not_off` / `archive_unchecked` when it does not read off. That switch
is the brain's: it also keeps the serve's idle upkeep from running the archive.

Config rows a round from this job writes, measured on a scratch stack (round 6): `maintenance.embed_daily_usd` and
`transcripts.archive.enabled` (the job, only when they differ), `maintenance.last_run` (the round's record, also on a
skip as `last_skip`). With the cap above 0 the embed step also writes `maintenance.embed_spend` and
`embed.content_drift_sweep.*`. A control round with the switch unset wrote the four `transcripts.archive.*` rows and the
`conversations` source; the job's rounds wrote neither.

Before a round the job refuses by name (exit 1, nothing runs) when a live source has a `local_path` (the round would
sync that checkout on its own slug scheme; on a scratch stack that added 16 duplicate pages beside the nightly
import's) or when it cannot set `maintenance.embed_daily_usd` to the site value `upkeep_embed_daily_usd`
(`GBRAIN_UPKEEP_EMBED_DAILY_USD`, default 0: the embed step skips with `embed_cap_off` and calls nothing). That cap is
admitted by estimate, so it is a budget, not a ceiling. Nothing here caps the nightly import's own embedding.

The job and the nightly import hold one lock (gbrainjob JOBS `brain_lock_wait`, `$STATE/locks/brain-write.lock` plus
a DB advisory lock) for their whole run. Upkeep yields: a tick that finds it held runs nothing and only grades. The
import waits up to 900 s for it, then fails naming the holder; its job timeout includes that wait.

The job is green only when a round CLOSED within 30 h (the record's `at` when its round is closed and clean, else the
job's own stamp `$STATE/upkeep-closed-at`) and nothing is failing: no failed step, no step in back-off or at three
consecutive failures, no round open longer than 30 h, `maintain --status` readable and not failing, overdue or off.
Each fault carries a key that stays the same for the life of the fault (`stale:<last closed>`, `open:<round start>`,
`failed:<step/scope/code>` and `backoff:<step/scope>` one per step, `unchecked:<why>`, `refused:<code>`, `off:...`), the
EFFECT `faults` lists them, and gbrain-stack-watch opens one finding per key: one page per fault, however the others
come and go beside it (a step that stays failed pages once while other steps fail and recover). A fault-keyed page
carries the key alone, never the receipt tail; the job prints codes, phase names and counts, no exception message and
no setting value except the cap's dollar figure in EFFECT, and its stderr goes to `$STATE/upkeep.log`. The watch also
pages when the last receipt, failed or ok, is older than 30 h. A failure gbrainjob writes itself carries a key too (`killed:timeout_5100s`, `unreachable:job_lock`,
`unreachable:brain-write`, `lock_error:...`, `no_effect:rc<n>`; JOBS `fault_keys`, upkeep only: a daily job's failed
run still pages every run). A backstop kill is a failure whatever the child exits with after it.

Every call outside the round has its own timeout (SQL 60 s, `config set` 60 s, `maintain --status` 120 s): preflight
is at most 540 s and grading at most 180 s inside the 600 s reserve, so with gbrainjob's 5100 s the script always ends
its own run and grades (a tick that starts with less than preflight + reserve left grades without a round).

Each tick gives `maintain` the time gbrainjob left it minus 600 s, then a TERM. Such a tick ends `out_of_time` and is
graded like any other (green while the last closed round is under 30 h old); gbrainjob's kill at 5100 s is only the
backstop. A TERM'd run writes no record, so the next tick runs the remaining work again; a round that never fits one
tick goes stale and pages.

### First deploy on an existing brain

Production on 2026-12-07 (read through the cron container): one source, `default`, no `local_path`;
`maintenance.last_run` at 2026-12-05T10:45:12Z, runner `serve`, its round OPEN since 2026-12-05T09:55:12Z with no step
recorded; no `maintenance.embed_daily_usd` key. So:

* The first tick WRITES `maintenance.embed_daily_usd` = the site value (0). That key is the brain's, not the job's: it
  also caps the serve's own idle upkeep (which does not run here today). Undo:
  `docker exec -u 502:20 gbrain-cron-1 gbrain config unset maintenance.embed_daily_usd` (back to upstream's $1/day).
* The first tick also WRITES `transcripts.archive.enabled` = false (production has no such row, so the archive would
  resolve on there). Undo: `docker exec -u 502:20 gbrain-cron-1 gbrain config unset transcripts.archive.enabled`.
* The first ticks are red until a round closes: `stale:none` (no closed round seen yet) and `open:2026-12-05T09:55:12.408Z`
  (the open round is older than 30 h), one page each, not one per tick.
* Rehearsal on a copy of this brain (card t_83265297, 2026-12-07: the nas-fleet standby copied into a scratch Postgres,
  embed cap 0, a counting stand-in for OpenAI and Anthropic). Resuming the 12-05 round: 112 s, round closed; 149 pages
  changed, only their `emotional_weight` (recompute_emotional_weight); no body, content_hash, slug or deleted_at
  changed, none added or removed; 53,090 page_facts_reconcile rows written, a `conversations` source row
  (transcript_archive; the job no longer runs that item, see above), no takes, no facts. A full fresh round: 111 s, no page changed, bookkeeping_gc deleted 0 rows.
  0 embedding or chat calls in all of it.
* Order: deploy just after the top of an hour (so no tick starts during the deploy), then run one round by hand under
  the lock and read it:
  `docker exec -u 502:20 gbrain-cron-1 gbrainjob run upkeep` (gbrainjob takes the brain-write lock; a hand run gets the
  same 5100 s budget as a tick), then `gbrainjob show upkeep` and `gbrain maintain --status`. Until that run the watch
  also pages `no result since the stack was armed`.

Deploy a new gbrain version = PR that moves `hosts/studio.toml` `revision` + the three image tags to the new master
sha, then `build`, `up`. No more `git -C ~/gbrain/app merge --ff-only` + `launchctl kickstart`.

The cron container is inert until `/state/ARMED` exists (`tick` returns without running), and it holds a Postgres
advisory lock (`pg_try_advisory_lock(7271, crc32('gbrain-cron-instance'))`) for its whole life: a second cron
container against the same database exits 1 instead of running jobs twice. Each job also takes its own
advisory lock for the run, so `gbrainjob run` from a second container skips.

## Proof (2026-11-20, Studio, beside the live launchd service)

`hosts/studio-proof.toml`: project `gbrain-proof`, ports 15433 / 18299 / 18185, volume `gbrain-pgdata-proof` =
`pg_basebackup` of the live `gbrain-pg` (replication connection over its own loopback, `--max-rate=150M`,
21:56 to 22:01 PT, 29 GB), brain repo = an APFS clone (`cp -c -R`, 20 s) mounted at the live path so
`ingest_log.source_ref` matches, scratch restic repo. Images built on the Studio by `gbrainctl build` from
`99aa9fca` (= master `9bd1cfeb` + `deploy/stack` only; `git diff 9bd1cfeb 99aa9fca -- . ':!deploy/stack'` is empty).
Final images: `422c0550` (same app code). Measured 2026-11-20 22:02-23:05 PT:

| check | result |
|---|---|
| same answers, `search` limit 5, 20 real recent Discord turns (what the mem0 prefetch sends) | 20/20 identical slug#chunk_id lists and order, live vs proof; live vs live 20/20 |
| same, with the proof's `query_cache` emptied (62,204 rows -> 0) so every proof search is computed fresh (1.1-5.7 s each), final images | 20/20 identical |
| a second set of 20 newer turns | 20/20 identical |
| health | server `/health` `{"status":"ok","engine":"postgres"}`, rerank-proxy `primary_ok: true`, `gbrainctl status` STATUS=ok |
| nightly-sync (99aa9fca image) | ok, 10 roots, 84 pages updated, brain clone committed; 1,560 s, of which ~20 min was one `git add -A` re-hashing an APFS clone whose mtimes all changed (proof artefact; see the git stat row) |
| nightly-sync again (422c0550, minimal stat checks, a probe page added to the clone) | ok in 411 s; the probe page is in the proof DB; commit authored by the host identity |
| pg-backup into a scratch restic repo | ok, 30.05 GB plain SQL in 196 s (cron at 2 cpus for the run), `restic dump` header `Dumped from 16.14 / by pg_dump 16.16`. Second run FAILED at `forget`: a lock left by a SIGPIPE'd `restic dump` in the previous (recreated) container, whose hostname differed, so `unlock` could not clear it before it aged 30 min. Fix: a stable cron `hostname` (98066431). Third run ok in 102 s, 3.3 MB added |
| deploy-parity, once | ok; with a wrong pin it fails naming both revisions |
| one cron per database | a second cron container exits 1 `another gbrain cron container holds this database's instance lock`; after a DB restart the cron container exits within 30 s and re-takes the lock (RestartCount 1) |
| git over the bind mount (live repo, read-only, `--no-optional-locks`) | container default stat checks 481 s, container `core.checkStat=minimal` 14 s, host native 3 s |
| downtime of a stop -> new containers -> up cycle (proof) | stop to `/health` ok 15.5 s, to first answered search 15.9 s (12.7 s of it is `up`, mostly the postgres healthcheck interval) |

Round 1 re-run (2026-11-21 09:11-10:10 PT, non-root images `fe172fe0` built at 502:20, a FRESH `pg_basebackup` of
live `gbrain-pg`, a new brain clone, 20 real recent Discord turns):

| check | result |
|---|---|
| uid | server, rerank-proxy and cron: image `User 502:20`, PID 1 `Uid 502`; `/state`, `/state/secrets/*`, `.pgpass` 502:20 0600/0700; `<gbrain_home>/.gbrain` tmpfs uid=502 mode 0700 |
| same answers, proof `query_cache` emptied (63,017 rows -> 0) | 20/20 identical, live vs live 20/20; then warm 20/20 |
| health | `gbrainctl up` -> server `/health` engine=postgres in 16.1 s (postgres start included); recreate of the app services only: 9.9 s; rerank `primary_ok: true`; `gbrainctl status` STATUS=ok rc 0 |
| bind mounts and volumes as 502 | nightly-sync ok 611.6 s, 10 roots, commit in the brain clone by the host identity, `.git/index` still 502:20; result files in the host receipts dir 502:20; pg-backup ok 102 s into the scratch restic repo on the cron-state volume; deploy-parity ok |
| .mdx-only night | stamp present, no change: `nothing_new`; one new `.mdx` only: the gate passes, `roots_imported: 10`, the page is in the proof DB (three probes) |
| amd64 | the three images build on ace-ai at uid 1000:1000 (the bun base user's uid: it is removed, getpwuid(1000) = `gbrain`, cron home `/state`) |

One cold compare on the earlier `b63f3b39` images, run AFTER the proof's own nightly import, gave 19/20: the extra
hit was the `shelly` page, which that import had just re-imported from a newer brain file (proof `updated_at`
2026-11-21 17:27Z vs live 2026-11-19). That is the proof DB being ahead of live, not the stack; the fresh-copy run
above is the comparison of record.

Cores and memory, 60 searches per side (20 new turns + 40 repeats), same moment, live = launchd processes, proof =
containers (cgroup): server 3.98 vs 3.16 CPU-s, rerank proxy 0.22 vs 0.08 CPU-s, server memory 364 MiB RSS vs
206 MiB, postgres CPU 6.3 % vs 4.5 % avg (docker stats), postgres memory 3.6 GiB vs 2.2 GiB (the proof's
shared_buffers were colder).

## Before the cutover (operator, no downtime)

1. Merge this PR (merge commit M). Then the pin PR: `hosts/studio.toml` `revision` = M, image tags
   `<M12>-arm64`; merge it (merge commit P). (Done by t_bb0e9194: M = `7969d968`, which also carries #11; the
   arm64 images were built on the Studio 2026-11-23, ids in `hosts/studio.toml`. `gbrain-stack-watch` accepts
   master = P: past the pin only in host tooling.) M is what the images are built from; P is what the deploy checkout
   is on, because only P carries the filled-in host profile (at M it still holds the `<placeholder>` pin and
   build/render refuse). `gbrainctl build` reads `revision` from the profile and builds M itself.
2. Create the 1P secure note `gbrain stack secrets v1` (Engineering vault) with four `KEY=base64` lines:
   * `TUNNEL_SSH_KEY_B64` a NEW ed25519 key for the rerank tunnel; authorize its public half on ACE-AI in
     `~ace/.ssh/authorized_keys` as `restrict,port-forwarding,permitopen="127.0.0.1:8084" ssh-ed25519 AAAA... gbrain-stack-tunnel`
   * `TUNNEL_KNOWN_HOSTS_B64` `ssh-keyscan -t ed25519 10.37.10.216 > /tmp/kh-ai`, then check it (below), then
     `base64 < /tmp/kh-ai`
   * `NAS_SSH_KEY_B64` the key restic uses for `truenas_admin@192.168.1.159` (today the Studio's `~/.ssh/id_ed25519`;
     a dedicated key authorized for that user is the better choice)
   * `NAS_KNOWN_HOSTS_B64` `ssh-keyscan -t ed25519 192.168.1.159 > /tmp/kh-nas`, then check it (below), then
     `base64 < /tmp/kh-nas`

   Check each scanned key before it goes into the note: a scan is unauthenticated, so compare its fingerprint with
   the one the host itself reports over the Studio's existing, already-trusted ssh (the connection the launchd
   tunnel and restic use today). The two lines of each pair must be identical; if not, stop:
   ```
   ssh-keygen -lf /tmp/kh-ai;  ssh ace@10.37.10.216 ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
   ssh-keygen -lf /tmp/kh-nas; ssh truenas_admin@192.168.1.159 ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
   rm /tmp/kh-ai /tmp/kh-nas   # after the note is saved
   ```
3. On the Studio: a deploy checkout at P (the pin PR's merge commit, NOT M), then build + render (render fails
   naming the key if step 2 is incomplete):
   ```
   git clone --reference ~/.hermes/mirrors/ANG-Ventures/gbrain-source.git https://github.com/ANG-Ventures/gbrain-source.git ~/gbrain-stack-live
   git -C ~/gbrain-stack-live checkout --no-overwrite-ignore --detach <P: the pin PR's merge sha>
   cd ~/gbrain-stack-live/deploy/stack && python3.14 ./gbrainctl build --host studio && python3.14 ./gbrainctl render --host studio
   ```

## Cutover (operator window: expect 20-30 s without gbrain)

Scripted (card t_bb0e9194): `python3.14 ./gbrain-cutover --host studio` prints every step below with its readback
and changes nothing (the P* preflight probes run: images at the pin, render, the hand-run postgres, launchd, cron
rows, the new tunnel key against ACE-AI, the NAS key, and the cron write guard on the two rows C1/C13 resume); `--apply` runs it and stops at the first readback that is not
ok. Undo from any point: `python3.14 ./gbrain-rollback --host studio [--apply]`; its launchd step (R4) is queued
through `~/.hermes/scripts/detached-run.py` (launchctl bootstrap is refused inside an agent gateway) and waited on.
A `--drill` profile that names a production pg container, volume or port is refused before any step runs.
Run both from a plain terminal in the deploy checkout; the scripts' C*/R* ids map onto the numbered steps here.
Cron row ids (hermes-home PR): `<export-row>` = `2127ecdb32ee` gbrain-observer-export, `<gbrain-stack-watch row>` =
`70c54de14efe`; both ship paused.

Drill (2026-11-23, ci-box, t_bb0e9194): the same scripts with `--drill` on a `pg_basebackup` copy of the live
`gbrain-pg` (29 GB, 48,898 pages, shared_buffers 6GB; prod caps; amd64 images built from the same revision).
Cutover downtime (stop of the old postgres -> server `/health` engine=postgres) 21.7 s with a re-render inside the
window, then 17.4 / 21.2 / 17.8 / 17.0 s once C6 ran `compose up -d` on P2's render (the render is ~10 s of 1P
reads); about 14 s of each is `compose up` waiting on the postgres healthcheck (interval 10 s). `gbrainctl status`
STATUS=ok rc 0 after every cutover; `gbrain search` from the cron container answered on the copy. Rollback, stack
down -> old postgres ready: 5.9 / 5.2 / 5.4 / 5.6 / 6.5 s, plus the launchd serve's own start in production (not in
the drill). Production adds the launchd bootout (C2) and the live shutdown checkpoint.

The proof's stop -> up cycle took 15.5 s to `/health`. Production adds the shutdown checkpoint of the live
`gbrain-pg` (6 GB shared_buffers; the proof copy's took 0.7 s with a cold cache) and one render through
op-cached-read. Callers degrade, they do not fail: the mem0 prefetch's gbrain leg times out to `[]` for the turns in
that window, `rail.sh` falls back to the cold CLI (which needs postgres, so it fails for those seconds).

```
cd ~/gbrain-stack-live/deploy/stack
U=$(id -u)
# 1. stop the scheduled jobs that the cron container replaces (pause, never delete)
hermes cron pause 9b1a4fdaaa2a   # gbrain-nightly-sync, export + import, left UNCHANGED for the rollback
hermes cron resume <export-row>  # gbrain-observer-export, 03:25, export only (new row, shipped paused; see hermes-home edits)
hermes cron pause a3bcde3fa92e   # gbrain-pg-backup
hermes cron pause 7d0b9686f64e   # gbrain-deploy-parity
# 2. downtime starts: stop + disable the launchd jobs (plists stay in ~/Library/LaunchAgents)
for l in ai.gbrain.serve ai.gbrain.rerank-proxy ai.gbrain.rerank-tunnel; do launchctl bootout gui/$U/$l; launchctl disable gui/$U/$l; done
# 2b. the brain repo index is shared by host git and the cron container: compare mtime+size only (else each side
#     rehashes all 18 GB after the other wrote the index; measured in the proof)
git -C ~/gbrain/brain config core.checkStat minimal && git -C ~/gbrain/brain config core.trustctime false
# 3. keep the hand-run postgres container for rollback, under another name. Its restart policy goes to `no` FIRST
#    (it is unless-stopped, read 2026-11-21): else an OrbStack or Mac restart starts it again next to the compose
#    postgres on the same volume and port 5433. Readback must print `no`; anything else: stop here.
docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' gbrain-pg            # unless-stopped (the rollback restores it)
docker update --restart=no gbrain-pg
docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' gbrain-pg            # no
docker stop -t 60 gbrain-pg && docker rename gbrain-pg gbrain-pg-launchd-era
# 4. the stack
python3.14 ./gbrainctl up --host studio --allow-prod
until curl -sf -m 3 http://127.0.0.1:8199/health | grep -q '"engine":"postgres"'; do sleep 1; done   # downtime ends
# 5. checks
python3.14 ./gbrainctl status --host studio                                # STATUS=ok
curl -s http://127.0.0.1:18085/health                                      # primary_ok true
~/gbrain/rail.sh search "somfy blinds" --limit 3                           # warm path answers
docker exec -u 502:20 gbrain-cron-1 touch -d @$(stat -f %m ~/gbrain/.gbrain/last-nightly-sync) /state/last-nightly-sync
#   no /state/last-nightly-sync.roots yet: the first container night is a full pass, then the fast path (t_39181985)
docker exec -u 502:20 gbrain-cron-1 gbrainjob run deploy-parity           # result=ok
docker exec -u 502:20 gbrain-cron-1 touch /state/ARMED && touch ~/.hermes/state/gbrain-stack/ARMED-AT
python3.14 ./gbrain-stack-watch --host studio; echo rc=$?                   # rc=0
# 6. only after a green night (03:30 nightly-sync + 04:15 pg-backup result lines ok):
docker rm gbrain-pg-launchd-era
```

## Rollback (to the launchd jobs)

Scripted: `gbrain-rollback` (above). By hand:

Each step has its readback; do not start the next step until it prints what the comment says.
```
cd ~/gbrain-stack-live/deploy/stack; U=$(id -u)
# R1. silence the stack watch first, or it pages "service NOT RUNNING" every hour once the stack is down
hermes cron pause <gbrain-stack-watch row>
hermes cron list --all --json | python3 -c 'import json,sys; d=json.load(sys.stdin); [print(j["id"], j.get("name"), j.get("enabled"), j.get("state")) for j in (d.get("jobs", d) if isinstance(d, dict) else d) if j.get("name") == "gbrain-stack-watch"]'   # enabled False / paused
# R2. the stack down
python3.14 ./gbrainctl down --host studio --allow-prod        # never `-v`: pgdata is external and stays
docker ps --filter label=com.docker.compose.project=gbrain -q | wc -l   # 0
# R3. the launchd-era postgres back, with its restart policy restored
docker rename gbrain-pg-launchd-era gbrain-pg && docker update --restart=unless-stopped gbrain-pg && docker start gbrain-pg
docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' gbrain-pg            # unless-stopped
until docker exec gbrain-pg pg_isready -q; do sleep 1; done; nc -z 127.0.0.1 5433 && echo pg-5433-ok   # pg-5433-ok
# R4. the launchd jobs
for l in ai.gbrain.rerank-tunnel ai.gbrain.rerank-proxy ai.gbrain.serve; do launchctl enable gui/$U/$l; launchctl bootstrap gui/$U ~/Library/LaunchAgents/$l.plist; done
for l in ai.gbrain.rerank-tunnel ai.gbrain.rerank-proxy ai.gbrain.serve; do launchctl print gui/$U/$l | grep -m1 'state ='; done   # state = running x3
until curl -sf -m 3 http://127.0.0.1:8199/health | grep -q '"engine":"postgres"'; do sleep 1; done; echo serve-ok   # serve-ok
curl -s http://127.0.0.1:18085/health   # answers; primary_ok false is the reranker host, not the rollback: go on to R5
# R5. the launchd-era cron rows
hermes cron pause <export-row>   # the export-only row; 9b1a4fdaaa2a below exports AND imports, as before
hermes cron resume 9b1a4fdaaa2a; hermes cron resume a3bcde3fa92e; hermes cron resume 7d0b9686f64e
hermes cron list --all --json | python3 -c 'import json,sys; d=json.load(sys.stdin); [print(j["id"], j.get("name"), j.get("enabled"), j.get("state")) for j in (d.get("jobs", d) if isinstance(d, dict) else d) if j["id"] in ("9b1a4fdaaa2a", "a3bcde3fa92e", "7d0b9686f64e")]'   # 3 rows: True scheduled
```
The data volume is the same in both directions; nothing is migrated, so rollback loses nothing written meanwhile.
After step 6 of the cutover (old container removed), rollback recreates it with the old `docker run` line from
ANG-Ventures/gbrain `deploy/gbrain-pg/docker-compose.yml` (same image digest, volume, port).

## Edits that ride with the cutover (not in this PR)

hermes-home (one PR, merged before the window; every row edit is a pause or a new row, nothing deleted):

* `cron/jobs.json` 9b1a4fdaaa2a gbrain-nightly-sync: NOT edited. It keeps its export + import command, so the
  rollback only resumes it.
* `cron/jobs.json` new row gbrain-observer-export (the `<export-row>` above): 03:25, export only (the
  workflow-observer `gbrain-sync.py` export, which writes INTO the brain repo from hermes data and stays on the
  host); the import half is the cron container's 03:30 `nightly-sync`. Ships `enabled: false`, `state: paused`,
  `paused_reason: "t_ab2fcba3 cutover resumes it when 9b1a4fdaaa2a is paused"`, so the two never export the same
  night. Cutover: pause 9b1a4fdaaa2a, resume this row. Rollback: pause this row, resume 9b1a4fdaaa2a.
* `cron/jobs.json` a3bcde3fa92e gbrain-pg-backup and 7d0b9686f64e gbrain-deploy-parity: NOT edited (t_bb0e9194:
  `enabled` merges into live, so an early merge would stop the backup before the window); `gbrain-cutover` C1
  pauses them live and `gbrain-rollback` R5 resumes them. The PR (hermes-home#14273) merges at the start of the
  window; the cutover's P5 preflight waits for its two paused rows to be live.
* `cron/jobs.json` new row gbrain-stack-watch: hourly, `no_agent`, `deliver` #alerts, script
  `gbrain-stack-watch.sh` = `exec python3.14 ~/gbrain-stack-live/deploy/stack/gbrain-stack-watch --host studio`.
* `scripts/gbrain-deploy-parity.sh`: header note "retired by the gbrain stack; see gbrain-stack-watch" (its
  `pgrep src/cli.ts serve` and `~/gbrain/app` checks are false once the serve is a container).
* `scripts/gbrain-pg-backup.sh`, `scripts/gbrain-rerank-tunnel.sh`: header note "retired by the gbrain stack";
  kept for the rollback.
* `fleet/ports.json` 8199 / 18085 owner `compose:gbrain/server` / `compose:gbrain/rerank-proxy` (were
  `launchd:ai.gbrain.*`); 18084 is no longer a host port (the tunnel lives inside the stack network).
* `fleet/background-jobs.json` (+ `.md`): the three `ai.gbrain.*` launchd entries -> disabled (rollback);
  add the `gbrain` compose project.
* `fleet/studio-checkout-sync.json`: drop the `ai.gbrain.rerank-proxy` unit (the proxy code is in the image now).
* `fleet/orbstack-policy.json` (+ its lint): count project `gbrain` as prod (it is: 2.0 + 4.0 + 0.5 + 0.25 + 2.0
  = 8.75 cores of caps, 22.3 GiB of mem_limit), or the drill admission keeps refusing every non-prod starter.
* `config/backup-lanes.json` gbrain-pg-backup lane: `tool` = the stack cron job; the success stamp path is unchanged.
* `fleet/ups-nut-studio/winddown-manifest.json`: stop the `gbrain` compose project instead of the launchd labels.

gbrain-ops skill (prose route, hermes-skills PR):

* "GitHub landing lane": replace "`git merge --ff-only gh/master` in `~/gbrain/app` -> `launchctl kickstart -k
  gui/$(id -u)/ai.gbrain.serve`" with "pin PR (`deploy/stack/site/hosts/studio.toml` revision + image tags) ->
  `gbrainctl build --host studio` -> `gbrainctl up --host studio --allow-prod` -> `gbrainctl status`"; the
  `gbrain-deploy-parity` paragraph becomes the `gbrain-stack-watch` paragraph.
* "Layout & invariants": the serve runs from the `gbrain-server` image, not `~/gbrain/app`; `~/gbrain/app` stays
  only as the launcher CLI's tree (cold CLI ops), and is no longer what production serves.
* "Postgres reality": the container is the `postgres` service of compose project `gbrain` (still named
  `gbrain-pg`, same volume, same port); recreate it with `gbrainctl compose --host studio --allow-prod -- up -d
  --force-recreate postgres`, not a hand `docker run`.
* "Nightly sync" / "Nightly pg_dump backup": the jobs run in the `gbrain-cron-1` container
  (`docker exec -u 502:20 gbrain-cron-1 gbrainjob show|run <job>`); logs in `/state` of that container; the
  stamp/skip counter moved from `~/gbrain/.gbrain/` to `/state`.
* "Reranker": the proxy and tunnel are the `rerank-proxy` / `rerank-tunnel` services; the tunnel uses its own
  restricted key (1P `gbrain stack secrets v1`); the proxy's fallback page now comes from `gbrain-stack-watch`.
* The ProcessType=Interactive and `launchctl bootstrap is blocked` notes become rollback-only.
