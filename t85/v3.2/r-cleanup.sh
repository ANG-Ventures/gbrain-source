#!/bin/bash
# t85/v3.2/r-cleanup.sh (rehearsal, ace-media): remove every container and file this card's rehearsal made; leave the
# pre-upgrade dump (/srv/ci/scratch/t_85e7b5f0/dump) untouched and print its size/mtime as the readback.
. "$(dirname "$0")/lib.sh"
set +e
for c in $(DK ps -a --filter "name=$CARD" --format '{{.Names}}') $(DK ps -a --filter "name=gbrain-t155-embed" --format '{{.Names}}'); do DK rm -f "$c" >/dev/null; done
echo "containers_left $(DK ps -a --filter "name=$CARD" --format '{{.Names}}' | wc -l)"
pkill -f "swap-freeze.py hol[d]" 2>/dev/null; echo "freeze_holders_left $(pgrep -fc 'swap-freeze.py hol[d]')"
DK run --rm -v /srv/ci/scratch:/s --entrypoint sh "$PGIMG" -c "rm -rf /s/$CARD"
echo "scratch_dir $( [ -e "/srv/ci/scratch/$CARD" ] && echo PRESENT || echo absent )"
echo "dump $(stat -c '%s %Y' "$DUMP")"
