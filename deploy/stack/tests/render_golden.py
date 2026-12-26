#!/usr/bin/env python3
"""Render golden for gbrainctl (refactor plan step 0.2, proof R; card t_b9e6cca1).

Renders each golden host with the real `gbrainctl render` CLI and a fake secret reader (no 1Password, no docker,
no vault), then records or compares:
  - sha256 of the rendered .env with its first line removed (the RENDERED header carries the commit and schema hash)
  - the .env key names, in order, and sha256 of each value (so a diff names the key that moved)
  - sha256 of every rendered secrets/* file, as [{sha256, path}] (digest first, see render())
  - the ordered list of secret references the reader was asked for
  - the RENDER= summary line

  python3 deploy/stack/tests/render_golden.py check     exit 0 when every host matches its golden, 1 with a diff
  python3 deploy/stack/tests/render_golden.py record    rewrite the goldens (only from the commit BEFORE a change)

The fake reader returns a fixed value per reference, derived from the reference text, so a changed reference, a
changed template, a changed constant or a changed host value all move a digest. stdlib only, python >= 3.11.
"""
from __future__ import annotations

import hashlib
import json
import os
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

STACK = Path(__file__).resolve().parents[1]
GBRAINCTL = STACK / "gbrainctl"
GOLDEN_DIR = Path(__file__).resolve().parent / "fixtures" / "render-golden"
HOSTS = ("studio", "nas-fleet", "nas-stores")
HOME_MARK = b"<HOME>"  # stands in for the scratch HOME; gbrainctl refuses <...> in a rendered .env value

FAKE_READER = """#!{python}
import json, sys
ref = sys.argv[1]
values = json.load(open({values!r}))
with open({log!r}, "a") as f:
    f.write(ref + "\\n")
if ref not in values:
    print("fake reader: unknown ref", file=sys.stderr)
    sys.exit(1)
sys.stdout.write(values[ref])
"""


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def fake_values(schema: dict, refs: dict[str, str]) -> dict[str, str]:
    """One fixed value per 1p reference (`refs`: site/secrets.toml [refs], the schema's `secret` -> reference). A
    reference read with `field` gets a note body with one FIELD=<value> line per field the schema reads from it
    (base64 when the file is base64-encoded)."""
    import base64
    notes: dict[str, list[str]] = {}
    values: dict[str, str] = {}
    for f in schema.get("file", []):
        if f.get("source") != "1p":
            continue
        ref = refs[f["secret"]]
        tag = sha(ref.encode())[:16]
        if f.get("field"):
            raw = f"fake-{f['field']}-{tag}\n".encode()
            v = base64.b64encode(raw).decode() if f.get("encoding") == "base64" else raw.decode().strip()
            notes.setdefault(ref, []).append(f"{f['field']}={v}")
        else:
            values[ref] = f"fake-{tag}"
    for ref, lines in notes.items():
        values[ref] = "\n".join(lines) + "\n"
    return values


def render(host: str, work: Path) -> dict:
    """Render `host` into work/stack with the fake reader; return its digest record."""
    schema = tomllib.loads((STACK / "env.schema.toml").read_text())
    values_file, log_file, reader = work / "values.json", work / "reader.log", work / "fake-reader"
    refs = tomllib.loads((STACK / "site" / "secrets.toml").read_text())["refs"]
    values_file.write_text(json.dumps(fake_values(schema, refs)))
    log_file.write_text("")
    reader.write_text(FAKE_READER.format(python=sys.executable, values=str(values_file), log=str(log_file)))
    reader.chmod(0o755)
    home, stack = work / "home", work / "stack"
    home.mkdir()
    # HOME: render mkdirs the host's receipts dirs under ~ and expands ~ in templates; keep both in the scratch dir.
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(home), "GBRAINCTL_OP_READER": str(reader)}
    r = subprocess.run([sys.executable, str(GBRAINCTL), "render", "--host", host, "--stack-dir", str(stack)],
                       capture_output=True, text=True, env=env, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"render_golden: gbrainctl render --host {host} rc={r.returncode}: {r.stderr.strip()[-400:]}")
    summary = r.stdout.strip().splitlines()[-1]
    # The scratch HOME differs per run; `~` in a host value expands to it. Replace it with HOME_MARK, not `~`, so an
    # expanded path and a literal `~` left unexpanded hash differently (Prism 34a9690a46b1).
    def norm(data: bytes) -> bytes:
        if HOME_MARK in data:
            raise SystemExit(f"render_golden: {host} rendered {HOME_MARK!r} itself; pick another HOME_MARK")
        return data.replace(str(home).encode(), HOME_MARK)
    env_lines = (stack / ".env").read_bytes().split(b"\n", 1)
    body = norm(env_lines[1] if len(env_lines) > 1 else b"")
    pairs = [line.split("=", 1) for line in body.decode().splitlines() if line]
    files = {p.relative_to(stack / "secrets").as_posix(): sha(norm(p.read_bytes()))
             for p in sorted((stack / "secrets").rglob("*")) if p.is_file()}
    return {
        "host": host,
        "render": summary,
        "env_sha256_without_header": sha(body),
        "env_keys": [k for k, _ in pairs],
        "env_sha256_by_key": {k: sha(v.encode()) for k, v in pairs},
        # A list of {sha256, path} objects, digest first: a digest never follows a file name such as
        # "openai-key", so gitleaks' generic-api-key rule has no key-like name to pair it with.
        "files": [{"sha256": d, "path": f} for f, d in files.items()],
        "reader_refs": log_file.read_text().splitlines(),
    }


def current(host: str) -> dict:
    with tempfile.TemporaryDirectory(prefix=f"render-golden-{host}-") as d:
        return render(host, Path(d))


def _by_path(v):
    if isinstance(v, list) and all(isinstance(e, dict) and "path" in e for e in v):
        return {e["path"]: e.get("sha256") for e in v}
    return v


def diff(want: dict, got: dict) -> list[str]:
    out = []
    for k in sorted(set(want) | set(got)):
        if want.get(k) == got.get(k):
            continue
        a, b = _by_path(want.get(k)), _by_path(got.get(k))
        if isinstance(a, dict) and isinstance(b, dict):
            for p in sorted(set(a) | set(b)):
                if a.get(p) != b.get(p):
                    out.append(f"{k}[{p}]: golden {a.get(p)} != now {b.get(p)}")
        else:
            out.append(f"{k}: golden {a!r} != now {b!r}")
    return out


def main(argv: list[str]) -> int:
    if argv not in (["check"], ["record"]):
        print(__doc__, file=sys.stderr)
        return 64
    bad = 0
    for host in HOSTS:
        got = current(host)
        path = GOLDEN_DIR / f"{host}.json"
        if argv == ["record"]:
            GOLDEN_DIR.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps(got, indent=2) + "\n")
            print(f"RECORDED host={host} files={len(got['files'])} refs={len(got['reader_refs'])}")
            continue
        want = json.loads(path.read_text())
        d = diff(want, got)
        bad += bool(d)
        print(f"GOLDEN={'ok' if not d else 'DIFF'} host={host} files={len(got['files'])} "
              f"refs={len(got['reader_refs'])}")
        for line in d:
            print(f"  {line}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
