"""t85/v2/proposed/test_maintenance_fence.py: proof for t85/v2/proposed/deploy-stack-maintenance-fence.patch.
Run from a gbrain-source checkout with the patch applied:
  python3 -m pytest -q -p no:cacheprovider <this file> --rootdir deploy/stack   (with PYTHONPATH=deploy/stack)
An open <stack>/MAINTENANCE marker makes the standby NOT eligible even when it is FRESH (during the upgrade window the
standby streams green's build WAL; it must never be promoted into that), and refuses a swap from a host that has one."""
import json
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path.cwd() / "deploy" / "stack"))
import gbrain_standby as SB  # noqa: E402
import gbrain_swap as SW  # noqa: E402

PIN = "a" * 40


def obs(**over):
    o = {"containers": {"primary-link": {"running": True},
                        "server": {"running": False, "status": "created", "image": "s", "revision": PIN},
                        "cron": {"running": False, "status": "created", "image": "c", "revision": PIN}},
         "pg": {"in_recovery": True, "receiver": "streaming", "last_msg_age_s": 0.4, "replay_lsn": "7D/5BEC278",
                "replay_ts_age_s": 3.0, "replay_advancing": None},
         "primary": {"current_lsn": "7D/5BEC278", "replay_lag_s": 0.1, "sender_state": "streaming",
                     "slot_wal_status": "reserved"},
         "pin": PIN, "rerank": {"primary_ok": True}}
    o.update(over)
    return o


def test_fresh_standby_is_eligible_without_a_window():
    assert SB.verdict(obs())["last"] == "STANDBY=FRESH lag_s=0.0 ELIGIBLE=yes"


def test_open_window_makes_a_fresh_standby_ineligible():
    v = SB.verdict(obs(maintenance={"card": "t_f628f63e", "reason": "gbrain v0.60 upgrade", "since": "2026-12-02"}))
    assert v["fresh"] is True and v["eligible"] is False
    assert v["last"].startswith("STANDBY=FRESH lag_s=0.0 ELIGIBLE=no reason=maintenance window t_f628f63e open")


def test_open_window_and_stale_reports_the_window_first():
    o = obs(maintenance={"card": "t_f628f63e", "reason": "upgrade"},
            primary={**obs()["primary"], "current_lsn": "7D/6BEC278", "replay_lag_s": 75.0})
    v = SB.verdict(o)
    assert v["eligible"] is False and "maintenance window t_f628f63e" in v["reason"]


def test_read_maintenance(tmp_path):
    assert SB.read_maintenance(tmp_path) is None
    (tmp_path / "MAINTENANCE").write_text(json.dumps({"card": "t_x", "reason": "r"}))
    assert SB.read_maintenance(tmp_path) == {"card": "t_x", "reason": "r"}
    (tmp_path / "MAINTENANCE").write_text("{not json")
    assert SB.read_maintenance(tmp_path)["card"] == "?unreadable"     # fail closed


class FakeSide:
    def __init__(self, name, host, answers):
        self.name, self.host, self.answers = name, {"name": name, **host}, answers

    def call(self, verb, *a, **k):
        return self.answers[verb]


def swap_with(old_status, doctor=None):
    doc = doctor or {"eligible": True, "reason": "", "last": "STANDBY=FRESH lag_s=0.0 ELIGIBLE=yes",
                     "primary_reachable": True}
    t = FakeSide("nas-fleet", {"link": {"keys_file": "/k"}, "_file": "hosts/nas-fleet.toml"}, {"_doctor": doc})
    o = FakeSide("studio", {"_file": "hosts/studio.toml", "standby": {"primary": "nas-fleet"}}, {"_status": old_status})
    return SW.Swap("s1", {}, t, o, o, Path("/nonexistent"))


def test_preflight_refuses_when_the_primary_has_an_open_window(monkeypatch):
    monkeypatch.setattr(SW.Swap, "log", lambda *a, **k: None, raising=False)
    sw = swap_with({"pg": {"in_recovery": False}, "maintenance": {"card": "t_f628f63e"}})
    with pytest.raises(SW.Refused, match="open maintenance window"):
        sw._preflight()


def test_preflight_passes_the_window_check_without_a_marker(monkeypatch):
    monkeypatch.setattr(SW.Swap, "log", lambda *a, **k: None, raising=False)
    sw = swap_with({"pg": {"in_recovery": False}, "maintenance": None, "pages": 1, "health": {}})
    assert sw._preflight()["doctor"].startswith("STANDBY=FRESH")
