#!/bin/bash
# t85/v3.1/99-cleanup.sh: remove everything this rehearsal made on ace-media; leave the pre-upgrade dump untouched.
. "$(dirname "$0")/lib.sh"
for c in $(DK ps -a --filter "name=$CARD" --format '{{.Names}}'); do DK rm -f "$c" >/dev/null; done
echo "containers_left $(DK ps -a --filter "name=$CARD" --format '{{.Names}}' | wc -l)"
# pgdata etc. are owned by the container's postgres uid: remove them from inside a container
DK run --rm -v "$D":/d --entrypoint sh "$PGIMG" -c 'rm -rf /d/pgdata /d/sb /d/gh /d/gh-embed /d/sock /d/sec' 
echo "dump $(stat -c '%s %Y' "$DUMP")"
