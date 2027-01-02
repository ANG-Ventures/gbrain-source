#!/bin/bash
# SCHEDULE: manual (run it after an edit of step 3, 4, 5, 7 or 8 in NAS-STORES.md)
# Runs the command blocks of NAS-STORES.md, as they stand in the file, in one throwaway container. Stand-ins: ssh, docker,
# findmnt, systemctl, and gbrainctl up to case 14; cases 15 to 22 (step 4 and the brain directory) run the real gbrainctl.
#   docker run --rm --name <card>-rig -v "$PWD/deploy/stack:/s:ro" ubuntu:24.04 bash /s/tests/rehearse-nas-stores.sh
# Cases 1 to 14 print what to read; 15 to 22 check themselves, and the last line is REHEARSAL=ok or REHEARSAL=FAILED (exit 1).
[ -e /.dockerenv ] && [ -d /s/tests ] || { echo "only inside the throwaway container: it makes users and edits sudoers"; exit 2; }
mkdir -p /rb; awk '/^```sh/{f="/rb/b" n++ ".sh";p=1;next} /^```/{p=0} p{print > f}' n=0 /s/NAS-STORES.md
apt-get -qq update >/dev/null 2>&1; apt-get -qq install -y openssh-server git python3 sudo >/dev/null 2>&1
mkdir -p /run/sshd; useradd -m -u 1000 ace 2>/dev/null || usermod -l ace -d /home/ace -m ubuntu; echo 'ace ALL=(ALL) NOPASSWD:ALL' >/etc/sudoers.d/ace
S=/opt/stub; mkdir -p $S /dk; chmod 777 /dk
cat >$S/ssh <<'E'
#!/bin/bash
h=$1; shift; mkdir -p /hosts/$h; exec env HOME=/hosts/$h STUBHOST=$h bash -c "$*"
E
cat >$S/findmnt <<'E'
#!/bin/bash
echo "apps-ssd/stores/$(basename "${@: -1}")"
E
cat >$S/docker <<'E'
#!/bin/bash
case "$1 $2" in
 "volume ls") [ -e /dk/down ] && { echo "Cannot connect to the Docker daemon" >&2; exit 1; }; echo gbrainstores_pg_old; [ -e /dk/vol ] && echo gbrainstores_pg; exit 0;;
 "volume rm") [ -e /dk/inuse ] && { echo "Error: volume is in use" >&2; exit 1; }; rm /dk/vol && echo $3;;
 "volume inspect") [ -e /dk/vol ] && echo /srv/stores/gbrain-pg/pg;;
 "volume create") touch /dk/vol;;
 "run --rm") c="${*: -1}"; exec sudo -n sh -c "${c//\/r\//\/srv\/stores\/gbrain-pg\/}";;
esac
E
printf '#!/bin/bash\necho "systemctl $*"\n' >$S/systemctl
chmod +x $S/*; export PATH=$S:$PATH
sed -i "s#^Defaults.*secure_path.*#Defaults secure_path=\"$S:/usr/sbin:/usr/bin:/sbin:/bin\"#" /etc/sudoers
mkdir -p /hosts /srv/stores/gbrain-pg /srv/stores/gbrain-brain /home/ace/gbrain-stack-live/deploy/stack/standby; chmod 777 /hosts
G=/hosts/nas-stores/gbrain-stores/deploy/stack; mkdir -p $G; cp -r /s/. $G/; mv $G/gbrainctl $G/gbrainctl.real; chown -R ace /hosts
cat >$G/gbrainctl <<'E'
import os,subprocess
subprocess.run("sudo -n install -d -o 999 -m 700 /srv/stores/gbrain-pg/pg; touch /dk/vol; mkdir -p secrets/standby; echo LINKKEY>secrets/standby/link_key",shell=True)
print("""STANDBY_KEY_LINE='restrict,port-forwarding,from="10.37.10.61",permitopen="127.0.0.1:5433",permitopen="127.0.0.1:8199" ssh-ed25519 AAAAC3Nz+/= gbrain-standby@nas-stores'
STANDBY_REPL_VERIFIER='SCRAM-SHA-256$4096:c2FsdA==$YWJj+/=:ZGVm='
INIT=ok host=nas-stores""")
E
cat >/home/ace/gbrain-stack-live/deploy/stack/standby/primary-enable.sh <<'E'
#!/bin/bash
echo "PE $1 role=$STANDBY_REPL_ROLE slot=$STANDBY_SLOT mark=$STANDBY_MARK"
if [ $1 = apply ]; then : "${STANDBY_KEY_LINE:?set}" "${STANDBY_REPL_VERIFIER:?set}"; echo "APPLY=ok [$STANDBY_KEY_LINE] [$STANDBY_REPL_VERIFIER]"; fi
E
chmod +x /home/ace/gbrain-stack-live/deploy/stack/standby/primary-enable.sh; chown -R ace /home/ace $G
echo x >/etc/ssh/studiolink_authorized_keys
u() { sudo -u ace env PATH=$PATH HOME=/home/ace bash -c "$1"; }
render() { u "cd $G; mkdir -p secrets; echo $1 >.env; echo $1 >secrets/pg-password"; }
# the guest half of step 3, taken from the block
save() { u "cd $G; umask 077; $(grep 'secrets/standby \] && \[ ! -e' /rb/b2.sh | sed 's/^/B=~\/gbs-render.prev.tar; HOME=\/hosts\/nas-stores; B=\/hosts\/nas-stores\/gbs-render.prev.tar; /')"; }
H=/hosts/nas-stores
echo "== 1 step3 rollback, first install (no init): removes"; render one; u "bash /rb/b3.sh"
echo "== 2 step4: ls denied"; render one
printf '#!/bin/bash\n[ "$2" = ls ] && { echo "sudo: denied" >&2; exit 1; }; exec /usr/bin/sudo "$@"\n' >$S/sudo; chmod +x $S/sudo
u "bash /rb/b4.sh"; ls -A /srv/stores/gbrain-pg $H/.hermes 2>&1; rm $S/sudo
echo "== 3 step4 rollback before step4: refuses"; u "bash /rb/b5.sh"
echo "== 4 step4 not empty"; touch /srv/stores/gbrain-brain/f; u "bash /rb/b4.sh"; ls /srv/stores/gbrain-pg; rm /srv/stores/gbrain-brain/f
echo "== 5 step4 ok, step5"; u "$(cat /rb/b4.sh); $(cat /rb/b6.sh)"
echo "== 6 step5 hostile guest text"; for bad in "STANDBY_KEY_LINE='x'; touch /tmp/PWNED; y='z'" "STANDBY_KEY_LINE='restrict,port-forwarding,from=\"10.37.10.61\",permitopen=\"127.0.0.1:5433\",permitopen=\"127.0.0.1:8199\" ssh-ed25519 AAAA \$(touch /tmp/PWNED)'" "STANDBY_KEY_LINE='restrict,port-forwarding,from=\"0.0.0.0/0\",permitopen=\"127.0.0.1:22\",permitopen=\"127.0.0.1:8199\" ssh-ed25519 AAAA c'"; do
 mkdir -p /tmp/p; { echo "$bad"; echo "STANDBY_REPL_VERIFIER='SCRAM-SHA-256\$4096:c2FsdA==\$YWJj:ZGVm='"; } >/tmp/p/init.out; chown -R ace /tmp/p; u "P=/tmp/p; $(cat /rb/b6.sh)"; done; ls /tmp/PWNED
echo "== 7 step3 rollback after init with no saved render: refuses"; u "bash /rb/b3.sh"; ls -A $G/.env $G/secrets
echo "== 8 pin change: save, new render, back"; save; render two; save; u "bash /rb/b3.sh"; cat $G/.env $G/secrets/pg-password $G/secrets/standby/link_key; ls $H/gbs-render.prev.tar
echo "== 9 step4 rollback: volume in use"; touch /dk/inuse; u "bash /rb/b5.sh"; echo rc=$?; ls -d /srv/stores/gbrain-pg/pg /srv/stores/gbrain-brain/brain
echo "== 10 docker down"; rm /dk/inuse; touch /dk/down; u "bash /rb/b5.sh"; echo rc=$?; ls -d /srv/stores/gbrain-pg/pg; rm /dk/down
echo "== 11 ok"; u "bash /rb/b5.sh"; echo rc=$?; ls -A /srv/stores/*
echo "== 12 volume absent"; u "$(cat /rb/b4.sh)" >/dev/null; rm /dk/vol; u "bash /rb/b5.sh"; echo rc=$?; ls -A /srv/stores/*
echo "== 13 step7 + rollback"; u "bash /rb/b9.sh"; u "bash /rb/b10.sh"; ls /etc/ssh/sshd_config.d
echo "== 14 door key"; sed -n '/^K=/,/KEY=added/p' /rb/b11.sh >/tmp/k.sh; mkdir -p $H/.ssh /etc/ssh; : >/etc/ssh/mem0link_authorized_keys; chown -R ace $H/.ssh
echo 'ssh-ed25519 AAAA stores-doors@nas-stores' >$H/.ssh/stores_doors.pub; u "bash /tmp/k.sh"
printf 'ssh-ed25519 AAAA stores-doors@nas-stores\nssh-ed25519 EVIL stores-doors@nas-stores\n' >$H/.ssh/stores_doors.pub; u "bash /tmp/k.sh"; cat /etc/ssh/mem0link_authorized_keys

# Step 4, its rollback and the brain directory, with the real `gbrainctl standby init`.
D=/srv/stores/gbrain-brain B=$D/brain M=$H/.hermes/state/gbrain-stack/step4-made fails=0
mv $G/gbrainctl.real $G/gbrainctl
step4() { out=$(u "bash /rb/b4.sh" 2>&1); echo "$out" | sed 's/^\(STANDBY_[A-Z_]*=\).*/\1.../'; }
back() { out=$(u "bash /rb/b5.sh" 2>&1); rc=$?; echo "$out"; echo "rollback rc=$rc"; }
says() { if grep -qF -- "$1" <<<"$out"; then echo "ok: says '$1'"; else echo "FAIL: does not say '$1'"; fails=$((fails+1)); fi; }
t() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; fails=$((fails+1)); fi; }
clean() { rm -rf "${D:?}"/* "${D:?}"/.git /srv/stores/gbrain-pg/* $M /dk/vol $G/secrets/standby; }
sum() { (cd $B 2>/dev/null || { echo absent; exit; }; find . -printf '%p %y %U %m %s %T@ %l\n' | sort; find . -type f -exec sha256sum {} + | sort) | sha256sum; }
copied() { u "git init -q $B && cd $B && mkdir people && echo page >people/a.md && git add . && git -c user.name=x -c user.email=x@example.com commit -qm one && echo new >people/b.md"; }
chown ace $D
gone() { t "the step's Postgres directory, volume, link key and marker are gone" "[ ! -e /srv/stores/gbrain-pg/pg ] && [ ! -e /dk/vol ] && [ ! -e $G/secrets/standby ] && [ ! -e $M ]"; }
stopped() { t "nothing was made" "[ ! -e $M ] && [ ! -e /srv/stores/gbrain-pg/pg ] && [ ! -e /dk/vol ]"; }

echo "== 15 step4 with a copied repository, then its rollback"; clean; copied; a=$(sum)
step4; says "$B was there, not changed"; says "INIT=ok host=nas-stores"; says "999 700 /srv/stores/gbrain-pg/pg"
t "the repository is unchanged after step 4" '[ "$a" = "$(sum)" ]'; t "the marker does not name brain" "[ -e $M ] && ! grep -q brain $M"
back; says "$B was not made by step 4: kept"; t "rc 0" "[ $rc = 0 ]"
t "the repository is unchanged after the rollback" '[ "$a" = "$(sum)" ]'; gone
echo "== 16 step4 on an empty dataset, then its rollback"; clean; step4; says "INIT=ok host=nas-stores"
t "brain is an empty repository of uid 1000, and the marker names it" "[ -d $B/.git ] && [ \$(stat -c %u $B) = 1000 ] && grep -qx brain $M"
back; t "rc 0" "[ $rc = 0 ]"; t "brain is gone" "[ ! -e $B ]"; gone
echo "== 17 step4 made brain, then the files came"; clean; step4 >/dev/null; rm -rf $B; copied; a=$(sum); back
says "$B got files after step 4: kept"; t "the repository is unchanged" '[ "$a" = "$(sum)" ]'; gone
echo "== 18 the same, a copy cut inside .git"; clean; step4 >/dev/null; echo part >$B/.git/objects/pack/p.pack; back
says "$B got files after step 4: kept"; t "the part is there" "[ -s $B/.git/objects/pack/p.pack ]"
echo "== 19 init fails after brain was made; a second run keeps the note, the rollback removes brain"; clean
mv $G/gbrainctl $G/x; step4 >/dev/null; mv $G/x $G/gbrainctl; step4; says "$B was there, not changed"; says "INIT=ok"
back; t "brain is gone" "[ ! -e $B ]"; gone
echo "== 20 what step4 refuses"
N="IS NOT A GIT WORK TREE OF UID 1000"
clean; mkdir $B; chown ace $B; step4; says "$N"; stopped
clean; u "git init -q --bare $B"; step4; says "$N"; stopped
clean; copied; chown -R 1234 $B; step4; says "$N"; stopped
clean; copied; mv $B /tmp/elsewhere; ln -s /tmp/elsewhere $B; step4; says "$N"; stopped
clean; copied; touch $D/other; step4; says "$D IS NOT EMPTY"; stopped
echo "== 21 gbrain-pg not empty, with a copied repository"; clean; copied; a=$(sum); touch /srv/stores/gbrain-pg/f; step4; says "/srv/stores/gbrain-pg IS NOT EMPTY"
t "the repository is unchanged, no marker" '[ "$a" = "$(sum)" ] && [ ! -e $M ]'
echo "== 22 volume in use, with a copied repository"; clean; copied; a=$(sum); step4 >/dev/null; touch /dk/inuse; back; rm /dk/inuse
says "volume in use: nothing deleted"; t "nothing was deleted" '[ $rc = 1 ] && [ "$a" = "$(sum)" ] && [ -d /srv/stores/gbrain-pg/pg ] && [ -e $M ]'
[ $fails = 0 ] && echo REHEARSAL=ok || { echo "REHEARSAL=FAILED ($fails)"; exit 1; }
