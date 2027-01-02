# NAS-STORES.md: gbrain's stack in the stores guest (card t_dc83fbd5)

Operator runbook. It brings gbrain up on `nas-stores` (10.37.10.61, the data-services guest on the TrueNAS box) as a
second warm standby of the Studio, from `site/hosts/nas-stores.toml`. nas-fleet's standby is not touched and stays
swappable the whole time. Nothing here promotes, and no caller notices any step.

All commands run on the Studio as the operator, in one `bash` shell (zsh reads the trailing comments as arguments). Do not run `render`, `standby` or `compose` with `--host nas-stores` on
the Studio itself: they belong on the guest. STANDBY.md explains the shape and the swap; this file has only what differs.

| Step | Changes | Down |
|---|---|---|
| 1 checkout, 2 images, 3 secrets, 4 init | the guest only | nothing |
| 5 link key line 1 | the Studio's Postgres (a role, one pg_hba line) and link keys file, online | nothing |
| 6 seed | reads the primary at 100 MB/s: 6 min (358 s for the 36 GB data directory, rehearsed 2026-12-30) | nothing |
| 7 link key line 2 (login), 8 doors | the guest; one key line on nas-fleet | nothing |

Stop when a proof line does not match. Before step 1, nas-fleet must read `STANDBY=FRESH ... ELIGIBLE=yes`:
`ssh nas-fleet 'cd ~/gbrain-standby/deploy/stack && python3 ./gbrainctl standby status --host nas-fleet | tail -1'`.

## 1. The checkout (the guest has no GitHub login)

```sh
M=<the merge commit of this PR, or a later master>
git -C ~/gbrain-stack-live fetch -q origin && git -C ~/gbrain-stack-live bundle create /tmp/gbs.bundle origin/master
scp -q /tmp/gbs.bundle nas-stores:/tmp/ && scp -q /tmp/gbs.bundle nas-fleet:/tmp/
ssh nas-stores "git init -q ~/gbrain-stores && cd ~/gbrain-stores && git fetch -q /tmp/gbs.bundle refs/remotes/origin/master \
  && git checkout -q --detach $M && git log --oneline -1; rm /tmp/gbs.bundle"
```
Proof: the last line names M.
Rollback: `ssh nas-stores 'rm -rf ~/gbrain-stores'` (after step 4 only together with step 4's rollback).

## 2. The images

nas-fleet built them for amd64 and uid 1000, which is `ace` on both guests, so they are copied, not built again.

```sh
T=2844409ed030-amd64     # the tag in site/hosts/nas-stores.toml
I="gbrain-server:$T gbrain-rerank:$T gbrain-cron:$T"
ssh nas-fleet "docker save $I | gzip -1" | ssh nas-stores 'gunzip | docker load'
ssh nas-stores 'docker pull -q pgvector/pgvector:pg16@sha256:1d533553fefe4f12e5d80c7b80622ba0c382abb5758856f52983d8789179f0fb
  docker pull -q alpine/socat@sha256:beb4a68d9e4fe6b0f21ea774a0fde6c31f580dde6368939ed70100c5385b015e'
for h in nas-fleet nas-stores; do echo "$h"; ssh $h "docker image inspect -f '{{.Id}} {{index .Config.Labels \"org.opencontainers.image.revision\"}}' $I"; done
```
Proof: the three lines are the same on both hosts, each with the full `revision` of the profile.
Rollback: `ssh nas-stores "docker image rm $I"`.

## 3. The secrets

The guest has the 1Password CLI and a token, and since about 2027-01-01 also the cached reader the profile names
(`~/.local/bin/op-cached-read`; on 2026-12-30 it was missing). A render on the guest itself has not been tried, so this step
keeps the tested way: nas-fleet has all three, the same user and the same home path. It renders
into a directory of its own and the files go to the guest through a pipe. They never touch the Studio's disk.

```sh
ssh nas-fleet "cd ~/gbrain-standby && git fetch -q /tmp/gbs.bundle refs/remotes/origin/master \
  && git worktree add -q --detach ~/gbrain-render-stores $M && cd ~/gbrain-render-stores/deploy/stack \
  && python3 ./gbrainctl render --host nas-stores --stack-dir ~/gbrain-render-stores/out; rm /tmp/gbs.bundle"
ssh nas-fleet 'cd ~/gbrain-render-stores/out && tar -cf - .env secrets' \
  | ssh nas-stores 'cd ~/gbrain-stores/deploy/stack && umask 077 && B=~/gbs-render.prev.tar || exit 1
    if [ -d secrets/standby ] && [ ! -e $B ]; then tar --exclude=secrets/standby -cpf $B.new .env secrets && mv $B.new $B || exit 1; fi
    tar -xpf -'
ssh nas-fleet 'cd ~/gbrain-render-stores/out && find .env secrets -type f | xargs sha256sum' \
  | ssh nas-stores 'cd ~/gbrain-stores/deploy/stack && sha256sum -c --quiet - && echo SUMS=ok
    head -1 .env; stat -c "%a %n" .env secrets secrets/pg-password'
ssh nas-fleet 'cd ~/gbrain-standby && git worktree remove --force ~/gbrain-render-stores && ls -d ~/gbrain-render-stores'
```
Proof: `RENDER=ok host=nas-stores keys=29 files=10 ... skipped=-`; `SUMS=ok` (it compares the files sent, not `secrets/standby`); the header says
`from hosts/nas-stores.toml`; modes 600, 700, 600; the last command says `No such file or directory`.
Rollback, which never touches `secrets/standby` (the link key and replication password `init` makes; they exist only here):
```sh
ssh nas-stores 'cd ~/gbrain-stores/deploy/stack && [ -d secrets ] || exit 1
  B=~/gbs-render.prev.tar
  if [ -d secrets/standby ]; then tar -tf $B .env secrets/pg-password >/dev/null || { echo "no saved render in $B: nothing removed"; exit 1; }; fi
  rm -f .env && find secrets -mindepth 1 -maxdepth 1 ! -name standby -exec rm -rf {} + || exit 1
  if [ -e $B ]; then tar -xpf $B && rm $B; fi; ls -A .env secrets'
```
After step 4 it needs the saved render and stops without it. To take a first install away, run step 4's rollback first.

A later pin change starts, once, by noting the guest's commit (`git rev-parse HEAD`) and deleting the render saved by the pin
change before it (`rm -f ~/gbs-render.prev.tar` on the guest): from here that older change can no longer be undone. Then it
repeats steps 1 to 3 (step 3 saves the current render in that file, mode 600; a retry of step 3 keeps it) and runs
`gbrainctl standby repin --host nas-stores --no-render` on the guest. Leave the file there after `REPIN=ok`: it is the way
back until the next pin change. To go back: check out the noted commit, run step 3's rollback, repin again.
`gbrainctl up` and a plain `repin` render first; on the guest that is not tested either, so do not use them there yet.

## 4. The directories and `standby init`

Compose would create missing bind directories as root, so they are made first. `init` makes the Postgres directory and
its volume. It never looks at the brain directory (`brain_source`), because that is on its own dataset, outside `data_root`:
it neither makes it nor changes a repository that is there.

The brain directory may be there already, because `gbrain-brain-copy` can fill it before this step ("The brain files"). If
`brain` is the only entry of its dataset and a git work tree of uid 1000, this step leaves it as it is. If the dataset is
empty, the step makes an empty repository and notes `brain` in the file `step4-made`. Anything else stops it.

```sh
P=$(mktemp -d)     # private (0700), on the Studio; step 5 removes it
ssh nas-stores 'sudo -n true || exit 1
  b=/srv/stores/gbrain-brain/brain m=~/.hermes/state/gbrain-stack/step4-made
  for d in gbrain-pg gbrain-brain; do
    s=$(findmnt -no SOURCE -M /srv/stores/$d); echo "$d on ${s:-NOTHING}"; [ "$s" = "apps-ssd/stores/$d" ] || exit 1
    l=$(sudo -n ls -A /srv/stores/$d) || { echo "/srv/stores/$d CANNOT BE READ"; exit 1; }
    if [ "$d/$l" = gbrain-brain/brain ]; then
      [ ! -L $b ] && [ "$(stat -c %u $b)" = 1000 ] && [ "$(git -C $b rev-parse --show-toplevel)" = $b ] \
        || { echo "$b IS NOT A GIT WORK TREE OF UID 1000"; exit 1; }
      echo "$b was there, not changed"
    else [ -z "$l" ] || { echo "/srv/stores/$d IS NOT EMPTY"; exit 1; }; fi
  done
  mkdir -p ~/.hermes/state/gbrain-stack ~/.hermes/state/gbrain-backup-stamps && touch $m || exit 1
  if [ -z "$l" ]; then     # the brain dataset, the last one read, is empty
    echo brain >> $m && sudo -n install -d -o 1000 -g 1000 -m 755 $b && git init -q $b || exit 1
  fi
  cd ~/gbrain-stores/deploy/stack && python3 ./gbrainctl standby init --host nas-stores' | tee "$P/init.out"
ssh nas-stores 'docker volume inspect -f "{{.Options.device}}" gbrainstores_pg; sudo -n stat -c "%u %a %n" /srv/stores/gbrain-pg/pg'
```
Proof: the first two lines are `gbrain-pg on apps-ssd/stores/gbrain-pg` and `gbrain-brain on apps-ssd/stores/gbrain-brain`
(with anything else, `CANNOT BE READ`, `IS NOT EMPTY` or `IS NOT A GIT WORK TREE`, the command ends there, before it writes: find
out whose data it is); with the brain files there, `/srv/stores/gbrain-brain/brain was there, not changed`; then `INIT=ok host=nas-stores`; then `/srv/stores/gbrain-pg/pg` and `999 700`.
Rollback, only while this guest has never been the primary. It runs only if this step got past its checks, and
deletes only what was made here. It keeps a brain directory that was there before, and one that got files after this step:
```sh
ssh nas-stores 'm=~/.hermes/state/gbrain-stack/step4-made; [ -e $m ] || { echo "step 4 made nothing"; exit 1; }
  b=/srv/stores/gbrain-brain/brain made=
  if ! grep -qx brain $m; then echo "$b was not made by step 4: kept"
  elif sudo -n test -e $b; then
    f=$(sudo -n find $b ! -type d \( ! -path "$b/.git/*" -o -path "$b/.git/objects/*" \) -print -quit) || exit 1
    if [ -n "$f" ]; then echo "$b got files after step 4: kept"; else made=$b; fi
  fi
  v=$(docker volume ls -q) || exit 1
  if echo "$v" | grep -qx gbrainstores_pg; then docker volume rm gbrainstores_pg || { echo "volume in use: nothing deleted"; exit 1; }; fi
  sudo -n rm -rf /srv/stores/gbrain-pg/pg $made \
    ~/gbrain-stores/deploy/stack/secrets/standby && rm $m'
```
`volume in use` means a container still holds it: run step 6's container removal first.

## 5. Link key line 1: the Studio lets the guest in

Export all five values. The script's defaults are nas-fleet's names: a run without `STANDBY_MARK`, `STANDBY_REPL_ROLE`
and `STANDBY_SLOT` replaces nas-fleet's live key line, and `undo` without them removes nas-fleet's standby.

```sh
cd ~/gbrain-stack-live/deploy/stack
v() { sed -n "s/^STANDBY_$1='\(.*\)'\$/\1/p" "$P/init.out"; }     # the guest's text is only ever data, never run by this shell
STANDBY_KEY_LINE=$(v KEY_LINE) STANDBY_REPL_VERIFIER=$(v REPL_VERIFIER)
kl='^restrict,port-forwarding,from="10\.37\.10\.61",permitopen="127\.0\.0\.1:5433",permitopen="127\.0\.0\.1:8199" ssh-ed25519 [A-Za-z0-9+/=]+( [A-Za-z0-9@._-]+)?$'
vf='^SCRAM-SHA-256\$[0-9]+:[A-Za-z0-9+/=]+\$[A-Za-z0-9+/=]+:[A-Za-z0-9+/=]+$'
if [[ $STANDBY_KEY_LINE =~ $kl && $STANDBY_REPL_VERIFIER =~ $vf ]]; then echo VALUES=ok
else echo "STOP: not what init prints"; unset STANDBY_KEY_LINE STANDBY_REPL_VERIFIER; fi     # apply refuses without them
export STANDBY_KEY_LINE STANDBY_REPL_VERIFIER \
  STANDBY_REPL_ROLE=gbrain_repl_nas_stores STANDBY_SLOT=gbrain_standby_nas_stores STANDBY_MARK='# gbrain-standby t_dc83fbd5'
standby/primary-enable.sh check     # role ABSENT, hba_loaded 0, slot ABSENT, key_line ABSENT
standby/primary-enable.sh apply     # role gbrain_repl_nas_stores, hba_loaded 1, hba_errors 0, key_line present, APPLY=ok
sudo -n grep -c 'gbrain-standby' /etc/ssh/studiolink_authorized_keys      # one more than before
rm -rf "$P"                         # the values stay in this shell; `standby init` prints them again if it is gone
```
Rollback, in this order (`undo` also resets the log cap that nas-fleet's slot needs, so it is set again):
```sh
ssh nas-stores 'cd ~/gbrain-stores/deploy/stack && python3 ./gbrainctl compose --host nas-stores --allow-prod -- stop postgres primary-link'
standby/primary-enable.sh undo      # in the shell with the five values; UNDO=ok
docker exec gbrain-pg psql -XAtq -U gbrain -d postgres -c "alter system set max_slot_wal_keep_size = '8GB'" -c "select pg_reload_conf()"
unset STANDBY_KEY_LINE STANDBY_REPL_VERIFIER STANDBY_REPL_ROLE STANDBY_SLOT STANDBY_MARK
standby/primary-enable.sh check     # nas-fleet's: role gbrain_repl, 8GB, slot active=true, key_line present
```

## 6. The seed and the doctor

```sh
ssh nas-stores 'cd ~/gbrain-stores/deploy/stack && python3 ./gbrainctl standby seed --host nas-stores
  python3 ./gbrainctl standby status --host nas-stores'
Q='select (select count(*) from pages), (select count(*) from content_chunks)'
docker exec gbrain-pg psql -XAtq -U gbrain -d gbrain -c "$Q"; ssh nas-stores "docker exec gbrain-pg psql -XAtq -U gbrain -d gbrain -c '$Q'"
ssh nas-fleet 'cd ~/gbrain-standby/deploy/stack && python3 ./gbrainctl standby status --host nas-fleet | tail -1'
```
Proof: `SEED=ok`; `link up`; `rerank primary_ok=True`; server and cron `stopped (created)`; last line
`STANDBY=FRESH lag_s=0.0 ELIGIBLE=yes`; both counts equal; nas-fleet still FRESH.
Rollback: step 5's, then `ssh nas-stores 'docker ps -aq --filter label=com.docker.compose.project=gbrain | xargs -r docker rm -f'`,
`ssh nas-stores 'docker volume rm gbrain_cron-state gbrain_gbrain-home'` (compose made them) and step 4's, which keeps copied brain files. The Studio keeps at most 8 GB of log for a standby that is down.

**Card FAB-GB2 (moving the data).** This seed already puts the replica on `apps-ssd/stores/gbrain-pg`, so the
`zfs send` of `tank/gbrain-standby` is not needed. If it is used anyway: the copied cluster carries nas-fleet's role,
slot, name and password in `postgresql.auto.conf`, and would stream as nas-fleet. Prefer the seed.

## 7. Link key line 2: the login the Studio uses once this guest is the primary

The Studio's key line itself is added by the swap (step `flip`). It needs the login and an existing keys file. The memory
store uses the same login, so a guest that already has it is left as it is.

```sh
ssh nas-stores 'sudo -n bash -euo pipefail' <<'E'
made=/etc/ssh/.gbrain-step7-made k=/etc/ssh/mem0link_authorized_keys c=/etc/ssh/sshd_config.d/60-mem0link.conf
touch $made
id _mem0link >/dev/null 2>&1 || { useradd -r -M -s /usr/sbin/nologin _mem0link; echo login >> $made; }
[ -e $k ] || { install -m 644 -o root -g root /dev/null $k; echo keys >> $made; }
if [ -e $c ]; then echo "$c was there, not changed:"; cat $c; else
cat > $c <<'EOF'
Match User _mem0link
  AuthorizedKeysFile /etc/ssh/mem0link_authorized_keys
  AllowTcpForwarding local
  AllowStreamLocalForwarding no
  AllowAgentForwarding no
  X11Forwarding no
  PermitTTY no
  ForceCommand /usr/bin/false
Match all
EOF
sshd -t || { rm $c; exit 1; }
echo conf >> $made; systemctl reload ssh
fi
echo "made here: $(xargs < $made)"
E
ssh nas-stores 'id _mem0link; sudo -n sshd -T -C user=_mem0link,host=x,addr=10.37.10.18 | grep -E "^(authorizedkeysfile|forcecommand|allowtcpforwarding|allowstreamlocalforwarding|permittty|permitopen)"'
```
Proof: the five values above and `permitopen any`, and a new `ssh nas-stores true` still works. If a file that was there gives
other values, stop: it is the memory store's, and changing it is a decision for that side. That includes
`allowstreamlocalforwarding yes`: `permitopen` limits TCP only, so with it a link key also reaches Unix sockets on the guest.
Rollback, only while the memory store does not use the login. It removes what this step made, and nothing once a key line is in:
```sh
ssh nas-stores 'sudo -n bash -euo pipefail' <<'E'
made=/etc/ssh/.gbrain-step7-made k=/etc/ssh/mem0link_authorized_keys c=/etc/ssh/sshd_config.d/60-mem0link.conf
[ ! -s $k ] || { echo "$k holds a key line: the login is in use, nothing removed"; exit 1; }
if grep -qx conf $made; then rm -f $c; sshd -t; systemctl reload ssh; fi
if grep -qx keys $made; then rm -f $k; fi
if grep -qx login $made; then userdel _mem0link; fi
rm $made
E
```

## 8. The doors

A promoted gbrain needs two listeners on the guest's loopback: 18829 (embeddings) and 18810 (the Claude relay, for
`think`). A standby needs neither, so this step can wait.

**Since 2026-12-31 the guest's Claude lane door holds both ports** (`lane-door.service`, declared in hermes-home
`fleet/ports.json`), so `stores-doors` is skipped. Only one of the two can hold them. Read first:
`ssh nas-stores 'ss -ltnH | grep -E "127.0.0.1:(18829|18810) "'`. Both should be there: skip to the proof.
If only 18829 is there, leave out its `-L` below: with a port already taken, ssh exits and neither door comes up. If neither
is there and the lane door is to be installed, install that and skip `stores-doors`; when it comes later, run this step's
rollback first.

Otherwise the doors come from nas-fleet, on the same box, over its `_mem0link` login:
```sh
ssh nas-stores 'ssh-keygen -q -t ed25519 -N "" -C stores-doors@nas-stores -f ~/.ssh/stores_doors
  echo "10.37.10.154 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAATMGrV+UWW+UbzHtp+NRXwkhbE5C6mVAk5zlWnpLsy" > ~/.ssh/stores_doors_known_hosts'
K=$(ssh nas-stores 'cat ~/.ssh/stores_doors.pub')
[[ $K =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+\ stores-doors@nas-stores$ ]] || K=     # one key on one line, else nothing is added: stop
[ -n "$K" ] && echo "restrict,port-forwarding,from=\"10.37.10.61\",permitopen=\"127.0.0.1:18810\",permitopen=\"127.0.0.1:18829\" $K # stores-doors t_dc83fbd5" \
  | ssh nas-fleet 'sudo -n tee -a /etc/ssh/mem0link_authorized_keys >/dev/null' && echo KEY=added
ssh nas-stores 'sudo -n tee /etc/systemd/system/stores-doors.service >/dev/null && sudo -n systemctl daemon-reload && sudo -n systemctl enable --now stores-doors' <<'E'
[Unit]
Description=embeddings door 18829 and Claude relay 18810 from nas-fleet (gbrain-source deploy/stack/NAS-STORES.md)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0
[Service]
User=ace
ExecStart=/usr/bin/ssh -F /dev/null -NT -i /home/ace/.ssh/stores_doors -o IdentitiesOnly=yes -o BatchMode=yes -o UserKnownHostsFile=/home/ace/.ssh/stores_doors_known_hosts -o StrictHostKeyChecking=yes -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -L 127.0.0.1:18810:127.0.0.1:18810 -L 127.0.0.1:18829:127.0.0.1:18829 _mem0link@10.37.10.154
Restart=always
RestartSec=15
[Install]
WantedBy=multi-user.target
E
```
Proof, on the guest and then from inside a container (`door-relay` carries both ports to the containers):
```sh
ssh nas-stores 'curl -s -o /dev/null -w "18829 %{http_code}\n" http://127.0.0.1:18829/c/gbrain/v1/models     # 401
  curl -s -o /dev/null -w "18810 %{http_code}\n" http://127.0.0.1:18810/health                                # 200
  cd ~/gbrain-stores/deploy/stack && python3 ./gbrainctl compose --host nas-stores --allow-prod -- up -d --no-deps door-relay
  docker run --rm --add-host host.docker.internal:host-gateway --entrypoint bun gbrain-server:2844409ed030-amd64 \
    -e "for (const u of [\"18829/c/gbrain/v1/models\",\"18810/health\"]) await fetch(\"http://host.docker.internal:\"+u).then(r=>console.log(\"container\",u,r.status))" # 401, 200
  ss -ltnH | awk "{print \$4}" | grep -E ":(5433|8199|18085|18810|18829)$"'
for p in 5433 8199 18085 18810 18829; do nc -z -w 2 10.37.10.61 $p && echo "$p OPEN ON THE LAN"; done; true
```
The listeners are all on 127.0.0.1, plus 172.17.0.1:18829 and 172.17.0.1:18810; the last loop prints nothing. 18810 asks
for no key, so `door-relay` takes only sources in docker's own address range there: a connection from the LAN is closed
without an answer (t_ab5a3ef0). The guest itself does get an answer on 172.17.0.1:18810: its own connection to that address
has 172.17.0.1 as its source (t_06dcefdd).
Rollback: `ssh nas-stores 'sudo -n systemctl disable --now stores-doors && sudo -n rm /etc/systemd/system/stores-doors.service'`,
stop `door-relay`, and remove the line tagged `stores-doors t_dc83fbd5` on nas-fleet.

## Before a swap to this host (not part of this card)

`gbrainctl swap --to nas-stores` refuses today: `studio.toml [standby] primary = 'nas-fleet', not 'nas-stores'`. Do not
answer it with `--no-reseed`: that skips the check, and after the promotion the Studio's callers would be linked to
nas-fleet. The change is one PR on `hosts/studio.toml` `[standby]`: `primary = "nas-stores"`,
`link_ssh = "_mem0link@10.37.10.61"`, and `link_host_key` = the guest's
`ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIuVWFXpECvQbAynd6BslAsa1UrG7FFlYJNanX0YNXq5` (read on the guest 2026-12-26). From
that merge on, nas-fleet can no longer be swapped to. Then both checkouts to that commit and `standby init --host studio`
on the Studio (STANDBY.md section 2, item 1).

A promoted guest needs two more things: the Claude relay inside the containers (step 8), and the brain files (next section).

## The brain files

The nightly import reads files only the Studio has. `gbrain-brain-copy` puts them on the guest and proves both sides equal.
On the Studio, in `deploy/stack` of a checkout that has the script:
```sh
python3.14 ./gbrain-brain-copy --to nas-stores push      # about 135 GB the first time; only what changed after that
python3.14 ./gbrain-brain-copy --to nas-stores check     # files and bytes per side, then BRAIN_COPY=ok; exit 1 on a difference
```
How the copy stays current: nothing runs it on a schedule. The Studio writes new files until the swap, so the copy is as old as
the last `push`. Run `push` the day before, and once more directly before `gbrainctl swap`, not while the 03:30 import runs;
start the swap only after `BRAIN_COPY=ok`. There is no later moment: the swap's first step makes the Studio's ROLE standby, and
`push` refuses from then on, because the guest's import also writes into that directory. The same command goes on to arm the
guest's cron. After the swap the exporters still write on the Studio, and nothing brings those files to the guest. Which side
owns the files from then on is not settled: settle it before the swap.

A push that ends with `rsync rc=255` lost its connection: run it again, and it goes on where it stopped, also inside a large
file. The receiver left on the guest ends itself after 5 minutes without data; start the next push after that
(`ssh nas-stores 'pgrep -af "^rsync --server .*gbrain-brain/brain/"'` prints nothing).

**State on 2027-01-01: the copy is not complete.** Long ssh streams from the Studio to this box were cut every few minutes
(t_9e7d8e14 looks for the cause). One file is 108 GB, and after a cut rsync reads the part that is there again on both sides
before it goes on, so a first fill may not end while that lasts. `check` says what is missing.
Undo of the first push (the guest's copy only; step 4's rollback never does this):
`ssh nas-stores 'rm -rf /srv/stores/gbrain-brain/brain'`, then step 4's `sudo -n install` and `git init` of that directory.

## Rehearsed

2026-12-26, on a pool host: two throwaway machines with Ubuntu 24.04 and docker 29.1.3, one as the Studio (real
Postgres and server images, an empty brain) and one as this guest, at the real addresses on a private network. The
profile was the committed one except `link_host_key`; the secrets were fake. Steps 1 to 6, 7's login file, 8's ssh command
and step 5's rollback beside nas-fleet's names ran with the results given as proof above. With the change of the section
before, `swap --to nas-stores --dry-run` printed `SWAP=dry-run`.

The same day, in one Ubuntu container with a real sshd and stand-ins for docker, findmnt, systemctl and gbrainctl: the
blocks of steps 3, 4 and 7 with their rollbacks, on a fresh guest, on a second pass (pin change), with a file already in
the brain directory, and with a drop-in and a key line of the memory store in place. Then, after the last edits: step 3's
rollback with and without a saved render, step 4 with an unreadable dataset, its rollback with the volume in use, absent
and docker down, step 5's values and step 8's key with hostile text from the guest, and step 7's new line.

2027-01-02, the same one-container rig, now kept as `tests/rehearse-nas-stores.sh` (its head says how to run it; t_91352069):
all those blocks again with the same results, then step 4 and its rollback with the real `gbrainctl standby init`. With a
copied repository in the brain directory, every file, mode and time in it was the same after step 4 and after the rollback.
On an empty dataset step 4 made the repository and the rollback removed it. Files that came in after step 4 stayed. A
directory that is no git work tree, a bare repository, another owner, a symlink and a second entry each stopped step 4.

2026-12-30, on the real guest (t_9ebd6a7f): steps 1 to 8 with the real secrets and images. A second Postgres on the guest,
restored from that day's backup (74,271 pages, 1,210,233 chunks), stood in for the Studio.
Every step gave the result named as proof above (step 3's said `files=11` until this rehearsal): step 1 15 s, step 2 22 s, step 3 19 s, steps 4, 5 and 7 1 s each, the seed
358 s, step 8 7 s. Then `swap --to nas-stores` 26 s (24.8 s without a search answer), an injected failure at `catchup` with
`swap undo` (17.8 s without an answer, 14 s of it the undo), the reseed of the old primary 472 s, and the swap back 26 s
(20.6 s). 200 real queries before and after, reranker off: 189 the same ten results in the same order, 197 after the 11 others were
asked again, 3 with 8 to 10 of the ten the same each time (cause not found); 20 with the reranker on: all the same.
Rollbacks 4 and 7 ran as written, 5 against the stand-in, 8 by the same actions; step 7's refuses after a swap, as it should, because the swap put
a key line in. Step 6's container removal was done by name instead.
Not rehearsed: the Studio's own side of step 5 (its OrbStack Postgres and link sshd), the seed across the LAN, and an armed
cron on this guest.
