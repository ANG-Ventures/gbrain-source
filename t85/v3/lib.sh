# t85/v3/lib.sh: shared helpers for the v3 rehearsal on ace-media scratch (sourced, not run).
# Everything here runs against an ISOLATED postgres container (--network none) on /srv/ci/scratch/<card>.
# Nothing here reaches a live host. No embedding key exists in any environment these helpers start, EXCEPT the one
# bounded real-embed sample (55-embed-sample-real.sh), which says so and counts its calls.
set -euo pipefail
umask 077
: "${CARD:=t_155ff341}"
: "${D:=/srv/ci/scratch/$CARD}"
: "${PG:=$CARD-pg}"                                  # rehearsal postgres container
: "${PGIMG:=pgvector/pgvector@sha256:1d533553fefe4f12e5d80c7b80622ba0c382abb5758856f52983d8789179f0fb}"  # = live compose pin (pg16)
: "${BUNIMG:=oven/bun:1.4.4-debian}"                 # = the v0.60 server image base (PR #20 41d33baf)
: "${DUMP:=/srv/ci/scratch/t_85e7b5f0/dump/gbrain-live.dump}"
: "${APP:=$D/app}"                                   # gbrain-source at the v0.60 build (PR #20 head 1e104270), deps installed
: "${APP048:=$D/app048}"                             # gbrain-source at OLD 7969d968 (v0.48.2), deps installed
: "${MAINT:=gbrain_maint}"                           # the window's maintenance superuser (RUNBOOK v3 step 3)
: "${APPROLE:=gbrain}"                               # the application role name (OID 10 outside the window, the restricted window role inside it)
export D PG APP APP048 BUNIMG CARD
DK() { sudo -n docker "$@"; }
# psql as the APPLICATION role name (gbrain), unaligned, stop on error. Usage: q <db> -c "..."  |  q <db> -f file
q() { local db=$1; shift; DK exec -i "$PG" psql -X -At -v ON_ERROR_STOP=1 -U "$APPROLE" -d "$db" "$@"; }
# psql as the OWNER (OID 10: named gbrain outside the window, gbrain_owner inside it): every operator step in the window
qo() { local db=$1; shift; DK exec -i "$PG" psql -X -At -v ON_ERROR_STOP=1 -U "${OWNER:-gbrain_owner}" -d "$db" "$@"; }
# psql as gbrain_maint: only the role renames (Postgres refuses to rename the session user)
qm() { local db=$1; shift; DK exec -i "$PG" psql -X -At -v ON_ERROR_STOP=1 -U "$MAINT" -d "$db" "$@"; }
# run a gbrain build (bun) against a rehearsal DB as role ${AS:-gbrain}. No key env; HOME/GBRAIN_HOME are scratch dirs.
# Extra docker args via XARGS (array name not supported in sh; space-separated string).
app() {
  local db=$1; shift
  # shellcheck disable=SC2086
  DK run --rm --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" ${XARGS:-} \
    -e HOME=/tmp -e GBRAIN_HOME=/gh -e "DATABASE_URL=postgresql://${AS:-$APPROLE}@127.0.0.1:5432/$db?sslmode=disable" \
    -e GBRAIN_TELEMETRY=off -v "$APP":/app:ro -v "${GH:-$D/gh}":/gh -v "$D/v3":/v3:ro -w /app "$BUNIMG" bun "$@"
}
# the same with stdin attached (put < file)
appi() {
  local db=$1; shift
  # shellcheck disable=SC2086
  DK run -i --rm --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" ${XARGS:-} \
    -e HOME=/tmp -e GBRAIN_HOME=/gh -e "DATABASE_URL=postgresql://${AS:-$APPROLE}@127.0.0.1:5432/$db?sslmode=disable" \
    -e GBRAIN_TELEMETRY=off -v "$APP":/app:ro -v "${GH:-$D/gh}":/gh -v "$D/v3":/v3:ro -w /app "$BUNIMG" bun "$@"
}
# search row count from a `search --json` stdout (which may open with a "[gbrain] ..." notice line)
nrows() { python3 -c 'import sys,json; r=sys.stdin.read(); i=0 if r.startswith("[") else r.find("\n[")+1; print(len(json.loads(r[i:])))' 2>/dev/null || echo ERR; }
phase() { printf '%s PHASE %s\n' "$(date -Is)" "$*"; }
t0() { T0=$(date +%s); }
t1() { printf '%s TIMING %s %ss\n' "$(date -Is)" "$1" "$(( $(date +%s) - T0 ))"; }
# the embed runs need the rendered config.json the live server copies into GBRAIN_HOME (server/entrypoint.sh): without it
# v0.60 refuses ("This brain has no explicit embedding model"). Same content as env.schema.toml's config.json template.
embed_home() {
  GH=$D/gh-embed; export GH; mkdir -p "$GH/.gbrain"; chmod 777 "$GH" "$GH/.gbrain"
  printf '%s\n' '{"engine":"postgres","embedding_model":"openai:text-embedding-3-large","embedding_dimensions":1536,"schema_pack":"gbrain-base-v2","mcp":{"publish_skills":true},"self_upgrade":{"mode":"off","mode_prompted":true},"link_resolution":{"global_basename":true},"provider_base_urls":{"llama-server-reranker":"http://rerank-proxy:18085/v1"}}' >"$GH/.gbrain/config.json"
  chmod 666 "$GH/.gbrain/config.json"
}
