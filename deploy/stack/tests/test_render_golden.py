"""deploy/stack/tests/test_render_golden.py: proof R for gbrainctl render (refactor plan step 0.2, card t_b9e6cca1).

  python3 deploy/stack/tests/test_render_golden.py -v      (stdlib only; CI runs this; pytest collects it too)

Renders studio, nas-fleet and nas-stores with a fake secret reader and compares every rendered file's digest, the .env
(header line removed) and the ordered list of secret references with fixtures/render-golden/<host>.json.
HostAddresses reads the same render plus the swap's own ssh values (they are not in the rendered .env).
A red here means what our install renders changed. If the change is on purpose, re-record with
`python3 deploy/stack/tests/render_golden.py record` and list each moved digest in the PR body.
"""
from __future__ import annotations

import json
import os
import re
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import gbrain_standby as SB  # noqa: E402
import gbrain_swap as SW  # noqa: E402
import render_golden  # noqa: E402


class RenderGolden(unittest.TestCase):
    def test_hosts_render_their_golden(self):
        for host in render_golden.HOSTS:
            with self.subTest(host=host):
                want = json.loads((render_golden.GOLDEN_DIR / f"{host}.json").read_text())
                got = render_golden.current(host)
                self.assertEqual(render_golden.diff(want, got), [])

    def test_render_is_deterministic(self):
        host = render_golden.HOSTS[0]
        self.assertEqual(render_golden.current(host), render_golden.current(host))


class HostAddresses(unittest.TestCase):
    """The NAS left 192.168.1.x in December 2026 and the profiles did not (card t_46fc8aac): the standby read FRESH
    while a swap could not reach the NAS, and the Studio's link after promotion named a dead address."""

    @staticmethod
    def swap_config(name: str) -> dict[str, str]:
        """What `render`, `standby init` and `swap` make of the profile, by the function that makes it."""
        h = SB.load(name, None)
        sb = SB.standby_cfg(h)
        with mock.patch.dict(os.environ, {"GBRAIN_SWAP_FORCE_REMOTE": "1"}):   # this box may be the host itself
            out = {"swap ssh": SW.Side(h).remote}
        out["link ssh_config"] = SB.ssh_config_text(sb)
        out["key line"] = SB.key_line(sb, "ssh-ed25519 AAAA x", sb.get("link_from") or h["lan_ip"])
        with tempfile.TemporaryDirectory() as d:
            render_golden.render(name, Path(d))
            out[".env"] = (Path(d) / "stack" / ".env").read_text()
        return out

    def test_no_retired_subnet(self):
        for name in render_golden.HOSTS:
            for what, text in self.swap_config(name).items():
                with self.subTest(host=name, value=what):
                    self.assertEqual(re.findall(r"\S*192\.168\.1\.\d+\S*", text), [])

    def test_profiles_agree_on_each_address(self):
        """One host, one address: a move that edits one profile and not the other goes red."""
        hosts = {n: SB.load(n, None) for n in render_golden.HOSTS}
        for name, h in hosts.items():
            with self.subTest(host=name):
                primary = hosts[h["standby"]["primary"]]
                self.assertEqual(h["swap"]["ssh"].split("@")[1], h["lan_ip"])
                self.assertEqual(h["standby"]["link_ssh"].split("@")[1], primary["lan_ip"])
                self.assertEqual(h["restic"]["repo"], primary["restic"]["repo"])

    def test_two_standbys_of_one_primary_share_no_name(self):
        """nas-fleet and nas-stores both follow the Studio (card t_dc83fbd5). A shared role, slot, key-line mark or
        stack dir would make the second one's setup overwrite the first one's live replication."""
        hosts = {n: SB.load(n, None) for n in render_golden.HOSTS}
        a, b = hosts["nas-fleet"], hosts["nas-stores"]
        for k in ("repl_role", "slot", "application_name", "mark"):
            self.assertNotEqual(a["standby"][k], b["standby"][k], k)
        for k in ("lan_ip", "stack_dir", "pg_volume"):
            self.assertNotEqual(a[k], b[k], k)
        for k in ("revision", "server_image", "rerank_image", "cron_image"):   # one pin, one set of amd64 images
            self.assertEqual(a[k], b[k], k)
        self.assertEqual(b["revision"], hosts["studio"]["revision"])


if __name__ == "__main__":
    unittest.main()
