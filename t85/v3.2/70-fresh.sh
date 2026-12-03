#!/bin/bash
# t85/v3.1/70-fresh.sh: a FRESH v0.60 install in the same rehearsal cluster (database `fresh`), the reference for step 4.
# init with the store's own embedding config (openai:text-embedding-3-large, 1536); no key, so the embed check is skipped.
. "$(dirname "$0")/lib.sh"
q postgres -c "drop database if exists fresh" -c "create database fresh"
t0
DK run --rm --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" -e HOME=/tmp -e GBRAIN_HOME=/tmp/ghf \
  -e GBRAIN_TELEMETRY=off -v "$APP":/app:ro -w /app "$BUNIMG" bun src/cli.ts init --non-interactive \
  --url "postgresql://gbrain@127.0.0.1:5432/fresh?sslmode=disable" --embedding-model openai:text-embedding-3-large \
  --embedding-dimensions 1536 --skip-embed-check --db-only >"$D/logs/fresh-init.log" 2>&1 || { echo "init rc=$?"; tail -5 "$D/logs/fresh-init.log"; }
t1 fresh_init
q fresh -c "select 'fresh_version', value from config where key='version'"
