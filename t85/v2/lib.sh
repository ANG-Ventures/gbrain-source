# t85/v2/lib.sh: shared helpers for the v2 rehearsal on ace-media scratch (sourced, not run).
# Everything here runs against an ISOLATED postgres container (--network none) on /srv/ci/scratch/<card>.
# Nothing here reaches a live host; no embedding/LLM key exists in any environment these scripts start.
set -euo pipefail
umask 077
: "${CARD:=t_f628f63e}"
: "${D:=/srv/ci/scratch/$CARD}"
: "${PG:=$CARD-pg}"                                  # rehearsal postgres container
: "${PGIMG:=pgvector/pgvector@sha256:1d533553fefe4f12e5d80c7b80622ba0c382abb5758856f52983d8789179f0fb}"  # = live compose pin (pg16)
: "${BUNIMG:=oven/bun:1.4.4-debian}"                 # = the v0.60 server image base (PR #20 41d33baf)
: "${DUMP:=/srv/ci/scratch/t_85e7b5f0/dump/gbrain-live.dump}"
: "${APP:=$D/app}"                                   # gbrain-source checkout at the v0.60 build (PR #20 head), deps installed
DK() { sudo -n docker "$@"; }
# psql as the live role (gbrain), unaligned, stop on error. Usage: q <db> -c "..."  |  q <db> -f file
q() { local db=$1; shift; DK exec -i "$PG" psql -X -At -v ON_ERROR_STOP=1 -U gbrain -d "$db" "$@"; }
# run v0.60 (bun) against a rehearsal DB. No key env is passed; HOME/GBRAIN_HOME are scratch dirs.
app() {
  local db=$1; shift
  DK run --rm --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" \
    -e HOME=/tmp -e GBRAIN_HOME=/gh -e "DATABASE_URL=postgresql://gbrain@127.0.0.1:5432/$db?sslmode=disable" \
    -e GBRAIN_TELEMETRY=off -v "$APP":/app:ro -v "$D/gh":/gh -v "$D/v2":/v2:ro -w /app "$BUNIMG" bun "$@"
}
# the same with stdin attached (put < file)
appi() {
  local db=$1; shift
  DK run -i --rm --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" \
    -e HOME=/tmp -e GBRAIN_HOME=/gh -e "DATABASE_URL=postgresql://gbrain@127.0.0.1:5432/$db?sslmode=disable" \
    -e GBRAIN_TELEMETRY=off -v "$APP":/app:ro -v "$D/gh":/gh -v "$D/v2":/v2:ro -w /app "$BUNIMG" bun "$@"
}
phase() { printf '%s PHASE %s\n' "$(date -Is)" "$*"; }
t0() { T0=$(date +%s); }
t1() { printf '%s TIMING %s %ss\n' "$(date -Is)" "$1" "$(( $(date +%s) - T0 ))"; }
