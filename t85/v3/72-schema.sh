#!/bin/bash
# t85/v3/72-schema.sh: step 4. Dump fresh and green schemas, classify every differing block (71-schema-compare.py),
# apply the cleanup (73-schema-cleanup.sql), dump and classify again.  Usage: 72-schema.sh [green=gbrain_v060]
. "$(dirname "$0")/lib.sh"
G=${1:-gbrain_v060}; S=$D/logs/schema; mkdir -p "$S"
dump() { DK exec "$PG" pg_dump -s -O -x -U gbrain -d "$1" >"$S/$2.schema.sql"; }
dump fresh fresh; dump "$G" green-before
python3 "$(dirname "$0")/71-schema-compare.py" "$S/fresh.schema.sql" "$S/green-before.schema.sql" | tee "$S/diff-before.txt" | grep -v '^[-+@ ]' 
# the two whitespace-only function bodies: replace them with the fresh text (CREATE OR REPLACE, same signature)
python3 - "$S/fresh.schema.sql" >"$S/fresh-functions.sql" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
for name in ("auto_enable_rls", "bump_page_generation_clock_fn"):
    m = re.search(r"CREATE FUNCTION public\.%s\(\).*?\$\$;\n" % name, s, re.S)
    print(m.group(0).replace("CREATE FUNCTION", "CREATE OR REPLACE FUNCTION", 1))
PY
q "$G" -f /dev/stdin <"$(dirname "$0")/73-schema-cleanup.sql"
q "$G" -f "/dev/stdin" <"$S/fresh-functions.sql" >/dev/null
dump "$G" green-after
python3 "$(dirname "$0")/71-schema-compare.py" "$S/fresh.schema.sql" "$S/green-after.schema.sql" | tee "$S/diff-after.txt" | grep -v '^[-+@ ]'
