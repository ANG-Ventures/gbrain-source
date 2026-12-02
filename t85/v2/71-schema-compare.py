#!/usr/bin/env python3
"""t85/v2/71-schema-compare.py: step 4. Compare `pg_dump -s -O -x` of a fresh v0.60 install (A) and the upgraded store
(B) object by object (the outside read's compare-schema.py keying), then classify every differing block:
  equal-after-normalization  column ORDER only (ALTER TABLE ADD COLUMN appends; same columns, types, defaults) or
                             whitespace only (function bodies), or pg_dump session lines (SET default_tablespace ...)
  real                       anything else (printed as a unified diff)
usage: 71-schema-compare.py fresh.schema.sql upgraded.schema.sql"""
import re, sys
from pathlib import Path
from collections import Counter
from difflib import unified_diff

header = re.compile(r'^-- Name: (.*?); Type: (.*?); Schema: (.*?); Owner: .*?$', re.M)
SESSION = ('SET default_tablespace', 'SET default_table_access_method')

def objects(p):
    s = Path(p).read_text(); h = list(header.finditer(s)); out = {}
    for k, m in enumerate(h):
        body = s[m.end():(h[k + 1].start() if k + 1 < len(h) else len(s))]
        keep = [l.rstrip() for l in body.splitlines() if l.strip() and not l.startswith(('--', '\\restrict', '\\unrestrict'))]
        out.setdefault((m[3], m[2], m[1]), []).append('\n'.join(keep) + '\n')
    return {k: sorted(v) for k, v in out.items()}

def norm(kind, text):
    lines = [l for l in text.splitlines() if not l.startswith(SESSION)]
    if kind == 'TABLE':   # column order: compare the column set
        cols = sorted(l.strip().rstrip(',') for l in lines if l.startswith('    '))
        rest = [l for l in lines if not l.startswith('    ')]
        return '\n'.join(rest + cols)
    if kind == 'FUNCTION':
        return re.sub(r'\s+', ' ', '\n'.join(lines)).strip()
    return '\n'.join(lines)

a, b = map(objects, sys.argv[1:3])
print('object_keys', len(a), len(b))
kinds = Counter()
for k in sorted(a.keys() | b.keys()):
    if a.get(k) == b.get(k):
        continue
    if k not in b:
        kind = 'only_fresh'
    elif k not in a:
        kind = 'only_upgraded'
    elif [norm(k[1], t) for t in a[k]] == [norm(k[1], t) for t in b[k]]:
        kind = 'equal_after_normalization'
    else:
        kind = 'changed_real'
    kinds[kind] += 1
    print(kind, *k, sep=' | ')
    if kind == 'changed_real':
        print(''.join(unified_diff(''.join(a[k]).splitlines(True), ''.join(b[k]).splitlines(True), n=1)), end='')
print('summary', dict(kinds), 'total', sum(kinds.values()))
