#!/bin/bash
# t85/v3/72-schema.sh: step 4. Dump fresh and green schemas, classify every differing block (71-schema-compare.py),
# apply the cleanup (73-schema-cleanup.sql), dump and classify again.  Usage: 72-schema.sh [green=gbrain_v060]
. "$(dirname "$0")/lib.sh"
G=${1:-gbrain_v060}; S=$D/logs/schema; mkdir -p "$S"
dump() { DK exec "$PG" pg_dump -s -O -x -U "${OWNER:-gbrain_owner}" -d "$1" >"$S/$2.schema.sql"; }
dump fresh fresh; dump "$G" green-before
python3 "$(dirname "$0")/71-schema-compare.py" "$S/fresh.schema.sql" "$S/green-before.schema.sql" | tee "$S/diff-before.txt" | { grep -v '^[-+@ ]' || true; }
# the two whitespace-only function bodies: replace them with the fresh text (CREATE OR REPLACE, same signature)
python3 - "$S/fresh.schema.sql" >"$S/fresh-functions.sql" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
for name in ("auto_enable_rls", "bump_page_generation_clock_fn"):
    m = re.search(r"CREATE FUNCTION public\.%s\(\).*?\$\$;\n" % name, s, re.S)
    print(m.group(0).replace("CREATE FUNCTION", "CREATE OR REPLACE FUNCTION", 1))
PY
qo "$G" -f /dev/stdin <"$(dirname "$0")/73-schema-cleanup.sql"
qo "$G" -f "/dev/stdin" <"$S/fresh-functions.sql" >/dev/null
dump "$G" green-after
python3 "$(dirname "$0")/71-schema-compare.py" "$S/fresh.schema.sql" "$S/green-after.schema.sql" | tee "$S/diff-after.txt" | { grep -v '^[-+@ ]' || true; }
# owners and ACLs (the outside read: -O -x never compared them): every OWNER TO / GRANT / REVOKE line, fresh vs green
DK exec "$PG" pg_dump -s -U "${OWNER:-gbrain_owner}" -d fresh | { grep -E '^(ALTER .* OWNER TO|GRANT|REVOKE)' || true; } | sort >"$S/fresh.acl"
DK exec "$PG" pg_dump -s -U "${OWNER:-gbrain_owner}" -d "$G" | { grep -E '^(ALTER .* OWNER TO|GRANT|REVOKE)' || true; } | { grep -v 't85_fence' || true; } | sort >"$S/green.acl"
echo "acl_lines fresh $(wc -l <"$S/fresh.acl") green $(wc -l <"$S/green.acl") only_fresh $(comm -23 "$S/fresh.acl" "$S/green.acl" | wc -l) only_green $(comm -13 "$S/fresh.acl" "$S/green.acl" | wc -l)"
comm -3 "$S/fresh.acl" "$S/green.acl" | head -10 | sed 's/^/acl_diff /'
echo "owner_roles fresh $(grep -o 'OWNER TO [a-z_]*' "$S/fresh.acl" | sort | uniq -c | tr '\n' ' ') green $(grep -o 'OWNER TO [a-z_]*' "$S/green.acl" | sort | uniq -c | tr '\n' ' ')"
