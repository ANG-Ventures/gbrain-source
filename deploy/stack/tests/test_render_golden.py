"""deploy/stack/tests/test_render_golden.py: proof R for gbrainctl render (refactor plan step 0.2, card t_b9e6cca1).

  python3 deploy/stack/tests/test_render_golden.py -v      (stdlib only; CI runs this; pytest collects it too)

Renders studio and nas-fleet with a fake secret reader and compares every rendered file's digest, the .env
(header line removed) and the ordered list of secret references with fixtures/render-golden/<host>.json.
A red here means what our install renders changed. If the change is on purpose, re-record with
`python3 deploy/stack/tests/render_golden.py record` and list each moved digest in the PR body.
"""
from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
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


if __name__ == "__main__":
    unittest.main()
