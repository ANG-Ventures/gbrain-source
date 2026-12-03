#!/usr/bin/env python3
"""t85/v3.2/nightly-reconcile.py: step 18's reconciliation (card t_d6ce2b68, fix 4). Every brain-repo file queued
during the window (modified after QUEUE_SINCE, the cron's last-nightly stamp read at preflight) under each nightly
import root must be a live page after the first nightly: matched the way the import's own readback matches
(lib/ingest-chunked.sh G4): pages.source_path = the path relative to the imported root, compared lowercased + NFC.
Per root: queued, paged (page updated at/after the nightly started), paged_unchanged (page exists, not rewritten:
the file's content was already in), missing. Exit 0 only when missing = 0 for every root.

  nightly-reconcile.py --brain <dir> --roots "<r1 r2 ...>" --since <epoch> --nightly-start <epoch> --exts "md mdx"
                       --psql "<command that runs psql against gbrain, reading SQL on stdin>"
"""
import argparse, os, subprocess, sys, unicodedata

ap = argparse.ArgumentParser()
ap.add_argument("--brain", required=True)
ap.add_argument("--roots", required=True)
ap.add_argument("--since", type=float, required=True)
ap.add_argument("--nightly-start", type=float, required=True)
ap.add_argument("--exts", default="md mdx")
ap.add_argument("--psql", required=True)
a = ap.parse_args()
exts = tuple("." + e for e in a.exts.split())
key = lambda p: unicodedata.normalize("NFC", p).lower()

def importable(rel: str) -> bool:   # the app walker's exclusions the readback also applies: dot dirs/files, brackets
    parts = rel.split("/")
    return not any(x.startswith(".") for x in parts) and "[" not in rel and "]" not in rel

queued = {}
for r in a.roots.split():
    base = os.path.join(a.brain, r)
    q = []
    if os.path.isdir(base):
        for dp, dn, fn in os.walk(base):
            dn[:] = [d for d in dn if not d.startswith(".")]
            for f in fn:
                if f.endswith(exts):
                    p = os.path.join(dp, f); rel = os.path.relpath(p, base)
                    if importable(rel) and os.stat(p).st_mtime > a.since:
                        q.append(rel)
    queued[r] = q

sql = ("select lower(source_path) || chr(9) || (extract(epoch from max(updated_at)))::bigint "
       "from pages where deleted_at is null and source_path is not null group by lower(source_path)")
out = subprocess.run(a.psql, shell=True, input=sql, capture_output=True, text=True)
if out.returncode:
    print("RECONCILE=error psql rc=%d %s" % (out.returncode, out.stderr.strip()[-300:])); sys.exit(2)
pages = {}
for line in out.stdout.splitlines():
    if "\t" in line:
        p, t = line.rsplit("\t", 1); pages[key(p)] = float(t)

bad = 0
for r, q in queued.items():
    fresh = old = 0; miss = []
    for rel in q:
        t = pages.get(key(rel))
        if t is None: miss.append(rel)
        elif t >= a.nightly_start - 1: fresh += 1
        else: old += 1
    bad += len(miss)
    print(f"root {r}: queued {len(q)} paged {fresh} paged_unchanged {old} missing {len(miss)}"
          + ("" if not miss else "  e.g. " + ", ".join(miss[:3])))
print(f"RECONCILE={'ok' if bad == 0 else 'MISSING'} roots={len(queued)} queued={sum(map(len, queued.values()))} missing={bad}")
sys.exit(0 if bad == 0 else 1)
