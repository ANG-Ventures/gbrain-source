#!/usr/bin/env python3
"""t85/v3.2/swap-freeze.py: hold the gbrain swap lock for the WHOLE window on one host (card t_d6ce2b68, fix 3).

`gbrainctl swap` (start, resume and undo alike) takes ~/.local/state/gbrain-swap/.lock with LOCK_EX|LOCK_NB and
refuses "another gbrainctl swap command holds ..." when it cannot (gbrain_swap.py `lock`). This tool takes the SAME
lock from a detached holder process and keeps it until `release`, so no swap can start on this host for the window.
Runbook step 1 runs `hold` on the Studio AND on nas-fleet; step 18 (or the end of a rollback) runs `release` on both.

  swap-freeze.py hold --reason "<card> window"   start the holder (refuses while a swap command holds the lock)
  swap-freeze.py check                           FREEZE=held pid=.. since=.. (rc 0) | FREEZE=free (rc 1)
  swap-freeze.py release                         stop the holder; FREEZE=released (lock free again)

GBRAIN_SWAP_STATE overrides the state dir exactly as it does for gbrain_swap.py. The holder survives the terminal that
started it (double fork, own session), not a reboot: `check` at every step finds a lost holder.
"""
import fcntl
import json
import os
import signal
import sys
import time
from pathlib import Path

ROOT = Path(os.path.expanduser(os.environ.get("GBRAIN_SWAP_STATE", "~/.local/state/gbrain-swap")))
LOCK = ROOT / ".lock"
INFO = ROOT / "t85-freeze.json"


def lock_is_free() -> bool:
    ROOT.mkdir(parents=True, exist_ok=True)
    with open(LOCK, "a") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return False
        fcntl.flock(f, fcntl.LOCK_UN)
        return True


def info() -> dict:
    try:
        return json.loads(INFO.read_text())
    except (OSError, ValueError):
        return {}


def alive(pid) -> bool:
    try:
        os.kill(int(pid), 0)
        return True
    except (OSError, TypeError, ValueError):
        return False


def check() -> int:
    i = info()
    if i and alive(i.get("pid")) and not lock_is_free():
        print(f"FREEZE=held pid={i['pid']} since={i.get('since')} reason={i.get('reason')!r} lock={LOCK}")
        return 0
    print(f"FREEZE=free lock={LOCK}" + (" (stale holder record)" if i else ""))
    return 1


def hold(reason: str) -> int:
    if check() == 0:
        return 0
    ROOT.mkdir(parents=True, exist_ok=True)
    r, w = os.pipe()
    if os.fork():                       # the caller: wait for the holder to report
        os.close(w)
        msg = os.read(r, 200).decode()
        print(msg.strip())
        return 0 if msg.startswith("FREEZE=held") else 1
    os.close(r)
    os.setsid()
    if os.fork():
        os._exit(0)
    f = open(LOCK, "a")
    try:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.write(w, f"FREEZE=refused a gbrainctl swap command holds {LOCK} now: let it finish first\n".encode())
        os._exit(1)
    INFO.write_text(json.dumps({"pid": os.getpid(), "since": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
                                "reason": reason}) + "\n")
    os.write(w, f"FREEZE=held pid={os.getpid()} lock={LOCK}\n".encode())
    os.close(w)
    fd = os.open(os.devnull, os.O_RDWR)
    for n in (0, 1, 2):
        os.dup2(fd, n)
    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    while True:
        time.sleep(3600)


def release() -> int:
    i = info()
    if i and alive(i.get("pid")):
        os.kill(int(i["pid"]), signal.SIGTERM)
        for _ in range(50):
            if not alive(i["pid"]):
                break
            time.sleep(0.1)
    INFO.unlink(missing_ok=True)
    ok = lock_is_free()
    print(f"FREEZE={'released' if ok else 'still-held-by-another-process'} lock={LOCK}")
    return 0 if ok else 1


if __name__ == "__main__":
    a = sys.argv[1:]
    if a[:1] == ["hold"]:
        sys.exit(hold(a[a.index("--reason") + 1] if "--reason" in a else "t85 window"))
    if a[:1] == ["check"]:
        sys.exit(check())
    if a[:1] == ["release"]:
        sys.exit(release())
    print(__doc__)
    sys.exit(64)
