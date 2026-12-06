#!/usr/bin/env python3
"""Owner-value lint for deploy/, as a ratchet (refactor plan step 4.2, card t_fa658abb).

  python3 deploy/owner_value_lint.py [--repo DIR] [--config FILE] [--list] [--json] [--print-baseline]
                                     [--base-ref REF [--pr-body FILE]]

Same design as ANG-Ventures/mem0-selfhost-deploy stack-tools/portability_lint.py: one value of ONE owner (our
addresses, vault, relay, pager, name, corpus) must not sit in product code under deploy/. Every tracked file under
deploy/ is scanned, except: *.md, *.lock, any tests/ or fixtures/ path component, test_*.py, the host-profile dir
deploy/stack/hosts/ (the one place a host value belongs), this lint and its config, and `allow_paths` {path: reason}.
A line carrying `noqa: owner-value` is not counted in any class; it is counted in its own ratchet row `noqa`
(baseline["noqa"]), so a marker cannot be added unseen.

Classes (the patterns live in the config, so this file names no owner value):
  host_literal    an IPv4 literal (127.0.0.1 and 0.0.0.0 pass) or a literal home path (/Users/<x>, /home/<x>,
                  ~/.hermes, ~/Projects, $HOME/.hermes, $HOME/Projects). Same rule as mem0's host_literal.
  secret_ref      a secret-store reference (op://...), a bare vault or item id, an age recipient or secret key
  relay           our subscription relay: lane names, the relay port key, relay port numbers
  pager           a channel id on a line that names a channel/alert/page, our alerts channel, our notifier
  owner_identity  the owner's name and handles, his OS account as a literal, our org, a .ace name
  nightly_import  the nightly import roots as a built-in default, and a commit author outside hosts/

Ratchet: `baseline` {class: {path: {"count": n, "lines": [...]}}}. A file at or below its count passes (below is
reported as "lower the count to N"); above it, or a file not in the class's baseline, FAILS. "lines" is where the
hits were when the count was recorded; it is information for the reader and is not enforced.

The base branch owns the WHOLE config on a PR (card t_da464095, operator ruling 2026-12-06). With --base-ref (the
PR job passes origin/<base>), the patterns, allow_paths and baseline in force are the base's
(git show REF:deploy/owner_value_lint.json), and the head's tree is scanned with them. The head's own
deploy/owner_value_lint.json is checked only as a diff against the base's: it may LOWER a count (a dropped row is
lowered to 0), and nothing else. A removed or added pattern, an added or removed allow_paths entry, a new baseline
row or a raised count FAILS, naming it. The single reviewed escape is a PR body line (--pr-body)
  owner-value-config-change: <reason>
with which the head's file is in force, as on master, and every config change is printed as INFO; the operator
reads such a PR by hand. A base with no file is the first landing: the head's file is used alone. On master
(no --base-ref) the file in the tree is used.

Exit 0 clean, 1 on any FAIL, 2 usage/config error. Last line: OWNER_VALUE_LINT=ok|fail <n> finding(s) (on stderr
with --json, so stdout is the JSON alone).
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve()
REPO = HERE.parents[1]
CONFIG = HERE.with_suffix(".json")
SCAN_ROOT = "deploy"
SKIP_DIRS = ("tests", "fixtures")
HOSTS_DIR = "deploy/stack/hosts/"
SELF = ("deploy/owner_value_lint.py", "deploy/owner_value_lint.json")
NOQA = "noqa: owner-value"
CLASSES = ("host_literal", "secret_ref", "relay", "pager", "owner_identity", "nightly_import")
NOQA_ROW = "noqa"                 # baseline row for lines carrying the marker; not a pattern class
ROWS = CLASSES + (NOQA_ROW,)
CONFIG_REL = "deploy/owner_value_lint.json"
LOOPBACK = {"127.0.0.1", "0.0.0.0"}
ESCAPE = "owner-value-config-change"   # the one reviewed escape (PR body line); see the docstring


def tracked(repo: Path) -> list[str]:
    r = subprocess.run(["git", "-C", str(repo), "ls-files", "-z", "--", SCAN_ROOT],
                       capture_output=True, text=True, env=git_env(), timeout=60)
    if r.returncode:
        raise RuntimeError(f"git ls-files in {repo} rc={r.returncode}: {r.stderr.strip()[:200]}")
    return sorted(p for p in r.stdout.split("\0") if p)


def scanned(rel: str) -> bool:
    parts = rel.split("/")
    return not (rel.endswith((".md", ".lock")) or rel.startswith(HOSTS_DIR) or rel in SELF
                or parts[-1].startswith("test_") or any(x in SKIP_DIRS for x in parts[:-1]))


def read_text(p: Path) -> str:
    raw = p.read_bytes()
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        return raw.decode("latin-1")   # every byte maps: an ASCII literal in a non-UTF-8 file is still seen


def git_env() -> dict:
    return {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}


def base_config_text(repo: Path, ref: str) -> str | None:
    """The base's config file at REF, or None when the base has none (first landing). A bad ref is an error."""
    def run(*a):
        return subprocess.run(["git", "-C", str(repo), *a], capture_output=True, text=True, env=git_env(), timeout=60)
    if run("rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}").returncode:
        raise RuntimeError(f"base ref {ref!r} not found in {repo} (fetch it first)")
    if run("cat-file", "-e", f"{ref}:{CONFIG_REL}").returncode:
        return None
    r = run("show", f"{ref}:{CONFIG_REL}")
    if r.returncode:
        raise RuntimeError(f"git show {ref}:{CONFIG_REL} rc={r.returncode}: {r.stderr.strip()[:200]}")
    return r.stdout


def load_config(path: Path, text: str | None = None) -> dict:
    cfg = json.loads(path.read_text() if text is None else text)
    for p, why in (cfg.get("allow_paths") or {}).items():
        if not str(why or "").strip():
            raise ValueError(f"{path}: allow_paths[{p!r}] has no reason")
    pats = cfg.get("patterns") or {}
    for cls in CLASSES:
        if not pats.get(cls):
            raise ValueError(f"{path}: patterns[{cls!r}] missing or empty")
    for cls in set(pats) | set(cfg.get("baseline") or {}):
        if cls not in CLASSES and not (cls == NOQA_ROW and cls not in pats):
            raise ValueError(f"{path}: unknown class {cls!r} (known: {', '.join(ROWS)})")
    try:
        cfg["_re"] = {cls: [re.compile(p) for p in pats[cls]] for cls in CLASSES}
    except re.error as e:
        raise ValueError(f"{path}: bad pattern: {e}") from e
    return cfg


def line_hits(cfg: dict, line: str) -> dict[str, int]:
    """-> {class: hits} for one line. The patterns are counted per match, so two refs on a line count two."""
    if NOQA in line:
        return {NOQA_ROW: 1}
    out = {}
    for cls, regs in cfg["_re"].items():
        n = 0
        for rx in regs:
            n += sum(1 for m in rx.finditer(line) if m.group(0) not in LOOPBACK)
        if n:
            out[cls] = n
    return out


def scan(repo: Path, cfg: dict) -> dict[str, dict[str, list[int]]]:
    """-> {class: {path: [line numbers, one entry per hit]}}."""
    allow = cfg.get("allow_paths") or {}
    found: dict[str, dict[str, list[int]]] = {c: {} for c in ROWS}
    for rel in tracked(repo):
        p = repo / rel
        if not scanned(rel) or rel in allow or not p.is_file():
            continue
        for i, line in enumerate(read_text(p).splitlines(), 1):
            for cls, n in line_hits(cfg, line).items():
                found[cls].setdefault(rel, []).extend([i] * n)
    return found


def counts(cfg: dict, cls: str) -> dict[str, int]:
    return {k: int(v["count"] if isinstance(v, dict) else v)
            for k, v in ((cfg.get("baseline") or {}).get(cls) or {}).items()}


def escape_reason(pr_body: str) -> str:
    """The single reviewed escape: a PR body line `owner-value-config-change: <reason>` (non-empty reason)."""
    m = re.search(rf"(?m)^\s*{re.escape(ESCAPE)}:[ \t]*(\S.*)$", pr_body or "")
    return m.group(1).strip() if m else ""


def config_diff(cfg: dict, base: dict) -> list[dict]:
    """The head's config vs the base's. A count may go down; every other change is listed (a FAIL unless escaped)."""
    out = []

    def rec(rule, path, msg):
        out.append({"rule": rule, "path": path, "msg": f"{CONFIG_REL}: {msg}"})
    for cls in CLASSES:
        hp, bp = cfg["patterns"][cls], base["patterns"][cls]
        for x in bp:
            if x not in hp:
                rec(f"{cls}_pattern_dropped", CONFIG_REL, f"drops a {cls} pattern: {x}")
        for x in hp:
            if x not in bp:
                rec(f"{cls}_pattern_added", CONFIG_REL, f"adds a {cls} pattern: {x}")
    ha, ba = set(cfg.get("allow_paths") or {}), set(base.get("allow_paths") or {})
    for rel in sorted(ha - ba):
        rec("allow_paths_added", rel, f"allow_paths adds {rel}")
    for rel in sorted(ba - ha):
        rec("allow_paths_removed", rel, f"allow_paths removes {rel}")
    for cls in ROWS:
        b, h = counts(base, cls), counts(cfg, cls)
        for rel, n in sorted(h.items()):
            if rel not in b:
                rec(f"{cls}_baseline_new_row", rel, f"adds a {cls} row for {rel} ({n})")
            elif n > b[rel]:
                rec(f"{cls}_baseline_raised", rel, f"{cls} count for {rel} raised {b[rel]} -> {n}")
    return out


def lint(repo: Path, cfg: dict, base: dict | None = None, pr_body: str = "") -> tuple[list[dict], list[dict], dict]:
    """-> (fails, infos, found). `base`: the base branch's config (PR mode), or None (master / first landing).

    PR mode: the base's config is the one in force (patterns, allow_paths, baseline); the head's file only lowers
    counts (a row the head drops is lowered to 0). With the escape line the head's file is in force instead."""
    fails, infos, eff = [], [], cfg
    if base is not None:
        diff = config_diff(cfg, base)
        why = escape_reason(pr_body)
        if why:
            for d in diff:
                d["msg"] += f" (accepted: {ESCAPE}: {why})"
            infos += diff
        else:
            for d in diff:
                d["msg"] += f"; the base branch owns the config, a PR may only lower a count (escape: a PR body line '{ESCAPE}: <reason>')"
            fails += diff
            h = {cls: counts(cfg, cls) for cls in ROWS}
            eff = dict(base, baseline={cls: {k: min(v, h[cls].get(k, 0)) for k, v in counts(base, cls).items()}
                                       for cls in ROWS})
    found = scan(repo, eff)
    for cls in ROWS:
        base_n = counts(eff, cls)
        for rel, lines in sorted(found[cls].items()):
            n, b = len(lines), base_n.get(rel)
            rec = {"rule": cls, "path": rel, "line": lines[0], "count": n, "baseline": b,
                   "msg": f"{rel}:{lines[0]} {n} {cls} hit(s), baseline {b if b is not None else 'none'} "
                          f"(lines {','.join(map(str, sorted(set(lines))))}). An owner value belongs in "
                          f"deploy/stack/hosts/<name>.toml or the site, read through the render."}
            (infos if b is not None and n <= b else fails).append(rec)
        for rel, b in sorted(base_n.items()):
            have = len(found[cls].get(rel, []))
            if have < b:
                infos.append({"rule": f"{cls}_baseline_stale", "path": rel, "count": have, "baseline": b,
                              "msg": f"{rel}: {have} {cls} hit(s), baseline {b}: lower the count to {have}"})
    return fails, infos, found


def baseline_of(found: dict) -> dict:
    return {cls: {rel: {"count": len(lines), "lines": sorted(set(lines))}
                  for rel, lines in sorted(found[cls].items())} for cls in ROWS}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--repo", default=str(REPO))
    ap.add_argument("--config", default=str(CONFIG))
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--list", action="store_true", help="print every hit as class path:line")
    ap.add_argument("--print-baseline", action="store_true", help="print today's counts as a baseline block")
    ap.add_argument("--base-ref", help="PR mode: the base branch ref (origin/<base>) whose config owns the baseline")
    ap.add_argument("--pr-body", help="PR mode: a file holding the PR body (a new row's reason may name its path)")
    a = ap.parse_args(argv)
    try:
        cfg = load_config(Path(a.config))
        base, body = None, ""
        if a.base_ref:
            text = base_config_text(Path(a.repo), a.base_ref)
            if text is None:
                print(f"INFO {a.base_ref} has no {CONFIG_REL}: first landing, the head's file is used",
                      file=sys.stderr)
            else:
                base = load_config(Path(f"{a.base_ref}:{CONFIG_REL}"), text)
            if a.pr_body:
                body = Path(a.pr_body).read_text(errors="replace")
        fails, infos, found = lint(Path(a.repo), cfg, base, body)
    except (OSError, ValueError, RuntimeError, KeyError) as e:
        print(f"OWNER_VALUE_LINT=error {e}", file=sys.stderr)
        return 2
    if a.print_baseline:
        print(json.dumps(baseline_of(found), indent=1))
        return 0
    if a.json:
        print(json.dumps({"fail": fails, "info": infos}, indent=1))
    else:
        if a.list:
            for cls in ROWS:
                for rel, lines in sorted(found[cls].items()):
                    for ln in sorted(set(lines)):
                        print(f"HIT {cls} {rel}:{ln}")
        for cls in ROWS:
            n = sum(len(v) for v in found[cls].values())
            print(f"INFO {cls}: {n} hit(s) in {len(found[cls])} file(s)")
        for f in infos:
            if f["rule"] not in ROWS:
                print(f"INFO {f['rule']}: {f['msg']}")
        for f in fails:
            print(f"FAIL {f['rule']}: {f['msg']}")
    print(f"OWNER_VALUE_LINT={'ok' if not fails else 'fail'} {len(fails)} finding(s)",
          file=sys.stderr if a.json else sys.stdout)
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
