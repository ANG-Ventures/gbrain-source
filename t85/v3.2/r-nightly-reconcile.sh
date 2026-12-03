#!/bin/bash
# t85/v3.2/r-nightly-reconcile.sh (rehearsal, ace-media): nightly-reconcile.py against a real v0.60 import.
# A fresh v0.60 database (recon), a synthetic brain with two roots; files are "queued" after a stamp, imported by
# v0.60's own `import <root>` (what lib/ingest-chunked.sh runs per root), then reconciled. Then one more file lands
# after the import (a file the nightly missed): the reconciliation must say MISSING and exit 1. Synthetic text only.
. "$(dirname "$0")/lib.sh"
set +e +o pipefail
V=$(cd "$(dirname "$0")" && pwd)
B=$D/brain-recon; DK run --rm -v "$D":/d --entrypoint rm "$PGIMG" -rf /d/brain-recon /d/gh-recon; mkdir -p "$B/vault/notes" "$B/entities" "$D/gh-recon"; chmod 777 "$D/gh-recon"
q postgres -c "drop database if exists recon" -c "create database recon" >/dev/null
DK run --rm --pull=never --network "container:$PG" -u "$(id -u):$(id -g)" -e HOME=/tmp -e GBRAIN_HOME=/gh -e GBRAIN_TELEMETRY=off \
  -v "$APP":/app:ro -v "$D/gh-recon":/gh -w /app "$BUNIMG" bun src/cli.ts init --non-interactive \
  --url "postgresql://gbrain@127.0.0.1:5432/recon?sslmode=disable" --embedding-model openai:text-embedding-3-large \
  --embedding-dimensions 1536 --skip-embed-check --db-only >"$D/logs/recon-init.log" 2>&1 || { echo "init failed"; tail -5 "$D/logs/recon-init.log"; }
mk() { printf -- '---\ntitle: %s\n---\n\nsynthetic reconcile fixture %s\n' "$2" "$2" >"$B/$1"; }
mk vault/old.md old; mk entities/old-e.md olde; touch -d '2 days ago' "$B/vault/old.md" "$B/entities/old-e.md"
SINCE=$(date -d '1 day ago' +%s)
for i in 1 2 3; do mk "vault/notes/w$i.md" "w$i"; done; mk vault/W-Upper.md upper; mk entities/e1.md e1; mk vault/.hidden.md hidden
echo "brain: $(find "$B" -name '*.md' | wc -l) files, queued after the stamp (excl. dot files): 5 + the old 2 not queued"
START=$(date +%s); sleep 1
for r in vault entities; do
  XARGS="-v $B:$B:ro" GH=$D/gh-recon AS=gbrain app recon src/cli.ts import "$B/$r" --no-embed >"$D/logs/recon-import-${r}.log" 2>&1; echo "import $r rc=$?"
done
PSQL="sudo -n docker exec -i $PG psql -X -At -v ON_ERROR_STOP=1 -U gbrain -d recon"
python3 "$V/nightly-reconcile.py" --brain "$B" --roots "vault entities media/books" --since "$SINCE" --nightly-start "$START" --psql "$PSQL"; echo "reconcile rc=$?"
echo "--- a file the nightly missed (written after the import)"
mk vault/notes/late.md late
python3 "$V/nightly-reconcile.py" --brain "$B" --roots "vault entities media/books" --since "$SINCE" --nightly-start "$START" --psql "$PSQL"; echo "reconcile rc=$?"
q recon -c "select 'pages', count(*), string_agg(source_path, ' ' order by source_path) from pages where deleted_at is null"
q postgres -c "drop database recon" >/dev/null
