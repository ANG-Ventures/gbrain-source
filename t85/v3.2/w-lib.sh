# t85/v3.2/w-lib.sh: the WINDOW library (card t_d6ce2b68), sourced by preflight.sh, embed-launch.sh, cutover.sh,
# rollback.sh and nightly-first.sh on the Studio. bash 3.2 compatible (macOS /bin/bash): no associative arrays, no
# ${v,,}, no mapfile, no GNU date/stat.
#
# Every script starts by READING the state (wstate below) and acts on what it finds. The state that is not in the
# database or on a host lives in ONE receipt file, $W/state.env (KEY=VALUE lines, the last one wins), written by the
# preflight before the window and by each step as it passes.
#
# Rehearsal: with T85_SIM=<dir> the four host-side surfaces that cannot exist on ace-media (the Studio's compose
# containers, the hermes cron table, the cron ARMED file, nas-fleet's canonical checkout and containers) are files
# under <dir>, driven by t85/v3.2/sim/gbrainctl. Postgres (primary AND standby), git checkouts, OIDs, renames, WAL and
# the fence are REAL in the rehearsal: only the container/cron/NAS-shell surfaces are simulated.
set -euo pipefail
umask 077
: "${CARD:=t_d6ce2b68}"
: "${W:=$HOME/gbrain-upgrade-v32/window}"            # receipts: state.env, logs, run dirs
: "${STACK_ROOT:=$HOME/gbrain-stack-live}"            # the live checkout (git root)
STACK=$STACK_ROOT/deploy/stack
: "${PGC:=gbrain-pg}"                                 # the Studio's postgres container
: "${NAS_SSH:=nas-fleet}"                             # ssh alias of the standby host
: "${NAS_ROOT:=~/gbrain-standby}"                     # nas-fleet CANONICAL checkout (gbrainctl resolves here)
: "${NAS_NEXT_ROOT:=~/gbrain-standby-next}"           # nas-fleet build checkout at P (step 0c), source of the pin
: "${NAS_PGC:=gbrain-pg}"                             # nas-fleet's postgres container (the standby)
: "${VCRONS:=70c54de14efe dd1e1edb0001}"              # gbrain-stack-watch, gbrain-standby-watch
: "${T85_SIM:=}"
# ace-media runs docker through sudo (the rehearsal); the Studio does not
if [ "${T85_DOCKER_SUDO:-0}" = 1 ]; then docker() { sudo -n docker "$@"; }; fi
mkdir -p "$W"
STATEF=$W/state.env
touch "$STATEF"

ts() { python3 -c 'import datetime;print(datetime.datetime.now().astimezone().isoformat(timespec="seconds"))'; }
say() { printf '%s %s\n' "$(ts)" "$*" | tee -a "$W/window.log" >&2; }
die() { say "REFUSED: $*"; exit 3; }
wset() { printf '%s=%s\n' "$1" "$2" >>"$STATEF"; say "receipt $1=$2"; }
wget_() { awk -F= -v k="$1" '$1==k{v=substr($0,length(k)+2)} END{print v}' "$STATEF"; }
need() { local v; v=$(wget_ "$1"); [ -n "$v" ] || die "receipt has no $1 (run the step that writes it first)"; printf '%s' "$v"; }

# ---------------------------------------------------------------- postgres (real in the rehearsal too)
PG() { local db=$1; shift; docker exec -i "$PGC" psql -X -At -v ON_ERROR_STOP=1 -U gbrain -d "$db" "$@"; }
# the standby (nas-fleet): over ssh on live, the rehearsal's standby container under T85_SIM
NASPG() {
  if [ -n "$T85_SIM" ]; then docker exec -i "$(cat "$T85_SIM/standby-container")" psql -X -At -v ON_ERROR_STOP=1 -U gbrain -p "$(cat "$T85_SIM/standby-port")" -d postgres "$@"
  else ssh -o BatchMode=yes "$NAS_SSH" docker exec -i "$NAS_PGC" psql -X -At -v ON_ERROR_STOP=1 -U gbrain -d postgres "$@"; fi
}
# one line per gbrain* database: oid|name|allowconn (catalog read from the postgres DB: works while a DB is closed)
dbrows() { PG postgres -c "select oid||'|'||datname||'|'||datallowconn from pg_database where datname like 'gbrain%' order by oid"; }
# name and allowconn of a database by OID ("-" when absent)
db_name() { PG postgres -c "select coalesce((select datname from pg_database where oid=$1),'-')"; }
db_open() { PG postgres -c "select coalesce((select datallowconn::text from pg_database where oid=$1),'-')"; }
# schema version of the database CURRENTLY named <name>, or "closed"/"absent"
db_version() {
  local o; o=$(PG postgres -c "select coalesce((select datallowconn::text from pg_database where datname='$1'),'absent')")
  case $o in absent) echo absent ;; false) echo closed ;; *) PG "$1" -c "select value from config where key='version'" ;; esac
}
fence_state() {  # fence status on the database named $1: "fenced|unfenced|..." or "closed"
  [ "$(db_version "$1")" = closed ] && { echo closed; return; }
  [ "$(PG "$1" -c "select count(*) from pg_proc where proname='t85_fence_status'")" = 0 ] && { echo none; return; }
  PG "$1" -c "select * from t85_fence_status()"
}
fp_of() { PG "$1" -c "select count(*)||' '||md5(string_agg(source_id||'/'||slug||':'||coalesce(content_hash,''),',' order by source_id,slug)) from pages where deleted_at is null"; }

# ---------------------------------------------------------------- the Studio stack
GCTL() {
  if [ -n "$T85_SIM" ]; then (cd "$STACK" && SIM="$T85_SIM" bash "$T85_SIM/bin/gbrainctl" "$@")
  else (cd "$STACK" && ./gbrainctl "$@"); fi
}
# svc_state <server|cron>: "<running|exited|absent> <revision label or ->"
svc_state() {
  if [ -n "$T85_SIM" ]; then cat "$T85_SIM/studio/$1" 2>/dev/null || echo "absent -"; return; fi
  local c=gbrain-$1-1 s r
  s=$(docker inspect "$c" --format '{{.State.Status}}' 2>/dev/null) || { echo "absent -"; return; }
  r=$(docker inspect "$c" --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' 2>/dev/null)
  echo "$s ${r:--}"
}
pg_started() {
  if [ -n "$T85_SIM" ]; then docker inspect "$PGC" --format '{{.State.StartedAt}}'; return; fi
  docker inspect "$PGC" --format '{{.State.StartedAt}}'
}
stack_sha() { git -C "$STACK_ROOT" rev-parse HEAD; }
toml_get() { sed -n "s/^$2 *= *\"\\(.*\\)\".*/\\1/p" "$1" | head -1; }
stack_rev() { toml_get "$STACK/hosts/studio.toml" revision; }
# ARMED on the cron-state volume. Readable with the cron container stopped (the volume carries it).
armed_get() {
  if [ -n "$T85_SIM" ]; then [ -e "$T85_SIM/studio/ARMED" ] && echo armed || echo disarmed; return; fi
  local vol; vol=$(docker inspect gbrain-cron-1 --format '{{range .Mounts}}{{if eq .Destination "/state"}}{{.Name}}{{end}}{{end}}')
  [ -n "$vol" ] || die "cannot find the cron-state volume of gbrain-cron-1"
  docker run --rm --network none -v "$vol:/s:ro" --entrypoint sh "$(docker inspect "$PGC" --format '{{.Config.Image}}')" \
    -c 'test -e /s/ARMED && echo armed || echo disarmed'
}
armed_set() {  # armed_set armed|disarmed
  if [ -n "$T85_SIM" ]; then if [ "$1" = armed ]; then touch "$T85_SIM/studio/ARMED"; else rm -f "$T85_SIM/studio/ARMED"; fi; return; fi
  if [ "$1" = armed ]; then docker exec gbrain-cron-1 touch /state/ARMED; else docker exec gbrain-cron-1 rm -f /state/ARMED; fi
}
# hermes crons: state of one job id ("scheduled", "paused", ...)
vcron_get() {
  if [ -n "$T85_SIM" ]; then cat "$T85_SIM/vcron/$1"; return; fi
  hermes cron list --all --json | python3 -c 'import json,sys
d=json.load(sys.stdin); J=d if isinstance(d,list) else d.get("jobs",d)
m=[j for j in J if j.get("id")==sys.argv[1]]
print((m[0].get("state") or "?") if m and m[0].get("enabled",True) else ("disabled" if m else "absent"))' "$1"
}
vcron_set() {  # vcron_set <id> paused|scheduled
  if [ -n "$T85_SIM" ]; then echo "$2" >"$T85_SIM/vcron/$1"; return; fi
  if [ "$2" = paused ]; then hermes cron pause "$1" >/dev/null; else hermes cron resume "$1" >/dev/null; fi
}

# ---------------------------------------------------------------- nas-fleet (the standby host)
NAS() {  # run a shell command in nas-fleet's CANONICAL stack dir
  if [ -n "$T85_SIM" ]; then (cd "$T85_SIM/nas/root/deploy/stack" && SIM="$T85_SIM" NAS_ROOT="$T85_SIM/nas/root" NAS_NEXT_ROOT="$T85_SIM/nas/next" bash -c "$1")
  else ssh -o BatchMode=yes "$NAS_SSH" "cd $NAS_ROOT/deploy/stack && $1"; fi
}
nas_sha() { NAS 'git -C ../.. rev-parse HEAD'; }
nas_svc() {  # nas_svc <server|cron>: "<state> <revision>"
  if [ -n "$T85_SIM" ]; then cat "$T85_SIM/nas/$1" 2>/dev/null || echo "absent -"; return; fi
  NAS "c=\$(docker ps -a --filter label=com.docker.compose.project=gbrain --filter label=com.docker.compose.service=$1 --format '{{.Names}}' | head -1); [ -n \"\$c\" ] && docker inspect \"\$c\" --format '{{.State.Status}} {{index .Config.Labels \"org.opencontainers.image.revision\"}}' || echo 'absent -'"
}
NASCTL() {
  if [ -n "$T85_SIM" ]; then NAS "bash $T85_SIM/bin/gbrainctl $*"; else NAS "./gbrainctl $*"; fi
}

# ---------------------------------------------------------------- the swap freeze (fix 3)
FREEZE_PY=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/swap-freeze.py
freeze_check_local() { python3 "$FREEZE_PY" check; }
freeze_check_nas() {
  if [ -n "$T85_SIM" ]; then GBRAIN_SWAP_STATE="$T85_SIM/nas/swap-state" python3 "$FREEZE_PY" check
  else ssh -o BatchMode=yes "$NAS_SSH" 'python3 ~/gbrain-upgrade-v32/swap-freeze.py check'; fi
}
freeze_required() {  # both hosts must hold the freeze for every window step
  freeze_check_local >/dev/null || die "the swap freeze is not held on this host (step 1: swap-freeze.py hold)"
  freeze_check_nas >/dev/null || die "the swap freeze is not held on nas-fleet (step 1: swap-freeze.py hold there)"
}

# ---------------------------------------------------------------- the state read every script starts with
wstate() {
  local B G
  B=$(wget_ BLUE_OID); G=$(wget_ GREEN_OID)
  echo "== state $(ts)"
  echo "databases (oid|name|allowconn):"; dbrows | sed 's/^/  /'
  [ -n "$B" ] && echo "blue  oid=$B name=$(db_name "$B") open=$(db_open "$B")"
  [ -n "$G" ] && echo "green oid=$G name=$(db_name "$G") open=$(db_open "$G")"
  for n in gbrain gbrain_v060 gbrain_v048; do echo "version[$n]=$(db_version "$n") fence[$n]=$(fence_state "$n")"; done
  echo "studio server=$(svc_state server) cron=$(svc_state cron) armed=$(armed_get) pg_started=$(pg_started)"
  echo "studio stack_sha=$(stack_sha) studio.toml revision=$(stack_rev)"
  for j in $VCRONS; do echo "vcron $j=$(vcron_get "$j")"; done
  echo "nas canonical_sha=$(nas_sha) server=$(nas_svc server) cron=$(nas_svc cron)"
  echo "freeze studio=$(freeze_check_local 2>/dev/null | tail -1) nas=$(freeze_check_nas 2>/dev/null | tail -1)"
}

# ---------------------------------------------------------------- the rename (fix 2)
# rename_to <blue_name> <blue_open> <green_name> <green_open>: bring the two databases, identified by their OIDs
# (BLUE_OID, GREEN_OID in the receipt, never by name), to the target names and connection flags.
# ONE transaction: close both, end their sessions, rename (the one holding `gbrain` moves away first), open the target
# side, commit. An interruption at ANY statement rolls the whole transaction back, so the databases are exactly as
# before and a re-run finishes it. A state left by an older recipe (both closed, renamed-but-closed) is read and
# finished the same way: the transaction always sets both flags explicitly.
# T85_INTERRUPT_AT=k (rehearsal only) ends this psql session right after statement k (a real connection loss).
rename_to() {
  local tb=$1 tbo=$2 tg=$3 tgo=$4 B G nb ng ob og s i=0
  B=$(need BLUE_OID); G=$(need GREEN_OID)
  nb=$(db_name "$B"); ng=$(db_name "$G"); ob=$(db_open "$B"); og=$(db_open "$G")
  [ "$nb" != - ] || die "no database with blue's OID $B"
  [ "$ng" != - ] || die "no database with green's OID $G"
  if [ "$nb|$ob|$ng|$og" = "$tb|$tbo|$tg|$tgo" ]; then say "rename: already at target ($tb open=$tbo, $tg open=$tgo)"; return 0; fi
  # a third database holding a target name is never renamed over or dropped here
  for t in "$tb" "$tg"; do
    s=$(PG postgres -c "select coalesce((select oid::text from pg_database where datname='$t' and oid not in ($B,$G)),'')")
    [ -z "$s" ] || die "database $t (oid $s) is neither blue nor green: resolve by hand"
  done
  local -a st=("begin" "alter database \"$nb\" with allow_connections false" "alter database \"$ng\" with allow_connections false"
    "select 'terminated', count(pg_terminate_backend(pid)) from pg_stat_activity where datid in ($B,$G) and pid<>pg_backend_pid()")
  # move the one currently named gbrain out of the way first (target names never collide inside the transaction)
  if [ "$nb" != "$tb" ] && [ "$ng" != "$tg" ]; then
    if [ "$nb" = gbrain ]; then st+=("alter database \"$nb\" rename to \"$tb\"" "alter database \"$ng\" rename to \"$tg\"")
    else st+=("alter database \"$ng\" rename to \"$tg\"" "alter database \"$nb\" rename to \"$tb\""); fi
  elif [ "$nb" != "$tb" ]; then st+=("alter database \"$nb\" rename to \"$tb\"")
  elif [ "$ng" != "$tg" ]; then st+=("alter database \"$ng\" rename to \"$tg\""); fi
  [ "$tbo" = true ] && st+=("alter database \"$tb\" with allow_connections true")
  [ "$tgo" = true ] && st+=("alter database \"$tg\" with allow_connections true")
  st+=("commit")
  local sql=""
  for s in "${st[@]}"; do   # bash32-array-ok: st always holds begin..commit
    i=$((i+1)); sql="$sql$s;"$'\n'
    [ "${T85_INTERRUPT_AT:-0}" = "$i" ] && sql="${sql}select pg_terminate_backend(pg_backend_pid());"$'\n'
  done
  say "rename: from blue=$nb/$ob green=$ng/$og to blue=$tb/$tbo green=$tg/$tgo (${#st[@]} statements, one transaction)"
  printf '%s' "$sql" >"$W/last-rename.sql"
  if ! printf '%s' "$sql" | PG postgres -f - >"$W/last-rename.out" 2>&1; then
    # the session ended early: either before COMMIT (all rolled back) or right after it (all done). Read which.
    if [ "$(db_name "$B")|$(db_open "$B")|$(db_name "$G")|$(db_open "$G")" = "$tb|$tbo|$tg|$tgo" ]; then
      say "rename: the session ended after COMMIT: done"; return 0
    fi
    say "rename: transaction did not commit (rolled back); state now: blue=$(db_name "$B")/$(db_open "$B") green=$(db_name "$G")/$(db_open "$G"); re-run to finish"
    return 1
  fi
  [ "$(db_name "$B")|$(db_open "$B")|$(db_name "$G")|$(db_open "$G")" = "$tb|$tbo|$tg|$tgo" ] || { say "rename: committed but readback differs"; return 1; }
  say "rename: done"
}

# ---------------------------------------------------------------- the guarded `up` (fix 2)
# up_guarded: start server+cron (and the other stack-built services) of the revision STACK's hosts/studio.toml pins,
# ONLY when the database named gbrain is the one that revision expects: M -> green's OID + schema 344, OLD -> blue's
# OID + schema 147. --no-deps and an explicit service list: postgres is never recreated (its StartedAt is compared).
up_guarded() {
  local rev want oid ver svcs before after M OLD B G
  M=$(need M); OLD=$(need OLD_REV); B=$(need BLUE_OID); G=$(need GREEN_OID)
  rev=$(stack_rev)
  case $rev in "$M") want="$G 344" ;; "$OLD") want="$B 147" ;; *) die "up: studio.toml revision $rev is neither M nor OLD" ;; esac
  oid=$(PG postgres -c "select coalesce((select oid::text from pg_database where datname='gbrain' and datallowconn),'closed')")
  [ "$oid" != closed ] || die "up: the database named gbrain is absent or closed"
  ver=$(PG gbrain -c "select value from config where key='version'")
  [ "$oid $ver" = "$want" ] || die "up: revision ${rev:0:12} expects gbrain = oid/schema $want, found $oid $ver"
  svcs=$(GCTL compose --host studio --allow-prod -- config --services | grep -vx postgres | tr '\n' ' ')
  [ -n "$svcs" ] || die "up: no services listed by compose config"
  before=$(pg_started)
  say "up: revision ${rev:0:12}, gbrain oid $oid schema $ver; services: $svcs"
  # shellcheck disable=SC2086
  GCTL up --host studio --allow-prod -- --no-deps $svcs
  after=$(pg_started)
  [ "$before" = "$after" ] || die "up: $PGC was recreated ($before -> $after)"
  GCTL status --host studio || die "up: gbrainctl status is not ok"
}
