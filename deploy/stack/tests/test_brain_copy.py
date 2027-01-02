"""deploy/stack/tests/test_brain_copy.py: gbrain-brain-copy (card t_ab5a3ef0) on two local directories. stdlib + pytest + rsync.

  python3 -m pytest deploy/stack/tests/test_brain_copy.py -q
"""
from __future__ import annotations

import importlib.machinery
import importlib.util
import os
import shutil
import subprocess
import time
import tomllib
from pathlib import Path

import pytest

STACK = Path(__file__).resolve().parents[1]
loader = importlib.machinery.SourceFileLoader("brain_copy", str(STACK / "gbrain-brain-copy"))
bc = importlib.util.module_from_spec(importlib.util.spec_from_loader("brain_copy", loader))
loader.exec_module(bc)

needs_rsync = pytest.mark.skipif(shutil.which("rsync") is None, reason="rsync not installed")


@pytest.fixture
def trees(tmp_path, monkeypatch):
    src, dst = tmp_path / "src", tmp_path / "dst"
    (src / ".git").mkdir(parents=True)
    (src / ".git" / "HEAD").write_text("ref: refs/heads/main\n")
    (src / "personal" / "é space").mkdir(parents=True)
    (src / "personal" / "é space" / "a\nb.md").write_text("one")
    (src / "personal" / "link.md").symlink_to("é space")
    dst.mkdir()
    monkeypatch.setattr(bc, "MIN_FILES", 1)
    return src, dst


def push(src, dst, role=Path("/nonexistent")):
    return bc.push(str(src), None, str(dst), role, "0")


@needs_rsync
def test_push_then_equal_and_deletes_follow(trees, capsys):
    src, dst = trees
    assert push(src, dst) == 0
    out = capsys.readouterr().out
    assert "source files=3 " in out and "target files=3 " in out and "BRAIN_COPY=ok differences=0" in out
    (src / "personal" / "é space" / "a\nb.md").unlink()
    assert push(src, dst) == 0
    assert not (dst / "personal" / "é space" / "a\nb.md").exists()


@needs_rsync
@pytest.mark.parametrize("change", ["missing", "extra", "size", "same-size"])
def test_check_fails_on_any_difference(trees, capsys, change):
    src, dst = trees
    push(src, dst)
    f = dst / "personal" / "é space" / "a\nb.md"
    if change == "missing":
        f.unlink()
    elif change == "extra":
        (dst / "new.md").write_text("")
    else:
        f.write_text("longer" if change == "size" else "two")
        os.utime(f, (1, 1))
    capsys.readouterr()
    assert bc.check(str(src), None, str(dst)) == 1
    assert "BRAIN_COPY=differs differences=1" in capsys.readouterr().out


@needs_rsync
def test_a_cut_push_keeps_the_sent_part_and_the_next_one_finishes(trees, monkeypatch):
    src, dst = trees
    big = src / "big.bin"
    big.write_bytes(os.urandom(8_000_000))
    real = bc.subprocess.run

    def cut(argv, **kw):                     # rsync is ended after 3 s at 1 MB/s: what a lost connection does to it
        if argv[0] != "rsync":
            return real(argv, **kw)
        p = bc.subprocess.Popen(argv, **kw)
        time.sleep(3)
        p.terminate()
        return bc.subprocess.CompletedProcess(argv, p.wait())

    monkeypatch.setattr(bc.subprocess, "run", cut)
    with pytest.raises(bc.Refused, match="rsync failed"):
        bc.push(str(src), None, str(dst), Path("/nonexistent"), "1M")
    monkeypatch.setattr(bc.subprocess, "run", real)
    assert 0 < (dst / "big.bin").stat().st_size < 8_000_000
    assert bc.check(str(src), None, str(dst)) == 1
    assert push(src, dst) == 0
    assert (dst / "big.bin").read_bytes() == big.read_bytes()


@needs_rsync
def test_push_refuses_before_it_deletes(trees, tmp_path, monkeypatch):
    src, dst = trees
    push(src, dst)
    before = bc.listing(str(dst))
    role = tmp_path / "ROLE"
    role.write_text("standby\n")
    with pytest.raises(bc.Refused, match="no longer the primary"):
        push(src, dst, role)
    monkeypatch.setattr(bc, "MIN_FILES", 1000)
    with pytest.raises(bc.Refused, match="fewer than"):
        push(src, dst)
    monkeypatch.setattr(bc, "MIN_FILES", 1)
    assert bc.listing(str(dst)) == before
    other = tmp_path / "other"
    other.mkdir()
    (other / "keep").write_text("x")
    for target in (other, tmp_path / "absent"):      # somebody else's directory; a directory nobody made
        with pytest.raises(bc.Refused, match="before rsync --delete"):
            push(src, target)
    assert (other / "keep").exists()


@pytest.mark.parametrize("stack, says", [("standby", "no longer the primary"), ("absent", "is not on this computer"),
                                         ("unreadable", "cannot be read")])
def test_push_reads_the_role_in_the_source_hosts_stack_folder(trees, tmp_path, monkeypatch, capsys, stack, says):
    # t_06dcefdd: `gbrainctl swap` writes ROLE in the profile's stack_dir; the tool runs from another checkout
    here, calls = tmp_path / "checkout", []
    (here / "site" / "hosts").mkdir(parents=True)
    (here / "site" / "hosts" / "a.toml").write_text(f'brain_source = "{trees[0]}"\nstack_dir = "~/live/stack"\n')
    (here / "site" / "hosts" / "b.toml").write_text('brain_source = "/b"\n[swap]\nssh = "b"\n')
    if stack == "standby":
        (tmp_path / "live" / "stack").mkdir(parents=True)
        (tmp_path / "live" / "stack" / "ROLE").write_text("standby\n")
    elif stack == "unreadable":
        (tmp_path / "live" / "stack" / "ROLE").mkdir(parents=True)
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setattr(bc, "HERE", here)
    monkeypatch.setattr(bc.subprocess, "run", lambda argv, **kw: calls.append(argv) or subprocess.CompletedProcess(argv, 1, b""))
    assert bc.main(["--from", "a", "--to", "b", "push"]) == 2
    assert says in capsys.readouterr().err and calls == []


def test_a_cut_listing_and_an_unreadable_root_are_errors(tmp_path):
    with pytest.raises(bc.Refused, match="ended early"):
        bc.parse_listing(b"1 1 a\0")
    with pytest.raises(bc.Refused):
        bc.listing(str(tmp_path / "absent"))


def test_hosts_name_both_ends():
    hosts = {n: tomllib.loads((STACK / "site" / "hosts" / f"{n}.toml").read_text()) for n in ("studio", "nas-stores")}
    assert hosts["studio"]["brain_source"] and hosts["nas-stores"]["brain_source"] and hosts["nas-stores"]["swap"]["ssh"]
