#!/usr/bin/env python3
# t85/v3.1/64-fence-refusals.py: group the fence refusals (and any other ERROR) the rehearsal postgres logged between two
# UTC instants, by refused operation + statement shape (literals and numbers masked). Used for the v0.48 soak, whose
# in-script read had a time-zone bug (fixed in 61-serve-soak.py). Prints shapes and counts only, never row text.
# Usage: 64-fence-refusals.py <since: 2026-12-03T06:32:20Z> <until: ...Z>
import collections, os, re, subprocess, sys
since, until = sys.argv[1], sys.argv[2]
r = subprocess.run(["sudo", "-n", "docker", "logs", "--since", since, "--until", until, os.environ["PG"]], capture_output=True, text=True)
lines = (r.stdout + r.stderr).splitlines()
def shape(s):
    s = re.sub(r"'(?:[^']|'')*'", "'?'", s); s = re.sub(r"\b\d+\b", "N", s)
    return re.sub(r"\s+", " ", s).strip()[:300]
ref, oth = collections.Counter(), collections.Counter()
for i, l in enumerate(lines):
    m = re.search(r"ERROR:\s+(.*)", l)
    if not m: continue
    msg, stmt = m.group(1), ""
    for j in range(i + 1, min(i + 5, len(lines))):
        sm = re.search(r"STATEMENT:\s+(.*)", lines[j])
        if sm:
            stmt = sm.group(1); k = j + 1
            while k < len(lines) and lines[k].startswith("\t") and len(stmt) < 600: stmt += " " + lines[k].strip(); k += 1
            break
    if "maintenance fence" in msg:
        w = re.search(r"\): (.*?) refused", msg); ref[(w.group(1) if w else msg[:80], shape(stmt))] += 1
    else: oth[(shape(msg)[:120], shape(stmt)[:160])] += 1
print(f"window {since} .. {until}")
print(f"fence_refusals_total {sum(ref.values())} distinct {len(ref)}")
for (w, st), n in ref.most_common(): print(f"  REFUSED x{n}  [{w}]  {st}")
print(f"other_pg_errors_total {sum(oth.values())} distinct {len(oth)}")
for (m, st), n in oth.most_common(): print(f"  ERROR x{n}  {m}  ||  {st}")
