"""deploy/owner_value_lint.py: red on a planted probe per class, green after removal, and the ratchet (card t_fa658abb,
refactor plan step 4.2). Hermetic: each case is a tmp git repo scanned with the REAL committed config's patterns."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
LINT = ROOT / "deploy" / "owner_value_lint.py"
CONFIG = ROOT / "deploy" / "owner_value_lint.json"
sys.path.insert(0, str(ROOT / "deploy"))
import owner_value_lint as ovl  # noqa: E402

# One planted line per class. Built from parts so this file is not itself a list of our values in one string.
PROBES = {
    "host_literal": 'HOST = "192.168.' + '1.159"\n',
    "secret_ref": 'REF = "op:' + '//vault/item/credential"\n',
    "relay": 'BASE = "http://h:' + '18810/v1"  # the claude-' + 'apr lane\n',
    "pager": 'ALERT_CHANNEL = "148052823' + '1286181948"\n',
    "owner_identity": 'AUTHOR = "Kyz' + 'creig"\n',
    "nightly_import": 'ROOTS="${GBRAIN_NIGHTLY_ROOTS:-' + 'vault personal}"\n',
}


def _env():
    return {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}


def git(repo, *args):
    subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, env=_env())


class OwnerValueLint(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name) / "r"
        (self.repo / "deploy" / "stack" / "hosts").mkdir(parents=True)
        (self.repo / "deploy" / "stack" / "a.py").write_text("PORT = 8199\n")
        (self.repo / "deploy" / "stack" / "hosts" / "h.toml").write_text(
            'lan_ip = "10.37.10.18"\ngit_name = "x"\nop_reader = "~/.hermes/scripts/op-cached-read"\n')
        git(self.repo, "init", "-q")
        self.cfg = Path(self.tmp.name) / "c.json"
        self.real = json.loads(CONFIG.read_text())
        self.write_cfg({})

    def tearDown(self):
        self.tmp.cleanup()

    def write_cfg(self, baseline, allow=None):
        self.cfg.write_text(json.dumps({"patterns": self.real["patterns"], "baseline": baseline,
                                        "allow_paths": allow or {}}))

    def plant(self, text, rel="deploy/stack/a.py"):
        p = self.repo / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)

    def run_lint(self, *extra):
        git(self.repo, "add", "-A")
        return subprocess.run([sys.executable, str(LINT), "--repo", str(self.repo), "--config", str(self.cfg), *extra],
                              capture_output=True, text=True, env=_env())

    def test_clean_repo_is_green_and_hosts_dir_is_exempt(self):
        r = self.run_lint()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("OWNER_VALUE_LINT=ok 0", r.stdout)

    def test_every_class_has_a_probe(self):
        self.assertEqual(set(PROBES), set(ovl.CLASSES))

    def test_a_planted_probe_per_class_is_red_then_green_after_removal(self):
        for cls, line in PROBES.items():
            with self.subTest(cls=cls):
                self.plant(line)
                r = self.run_lint()
                self.assertEqual(r.returncode, 1, f"{cls}: {r.stdout}")
                self.assertIn(f"FAIL {cls}: deploy/stack/a.py:1 ", r.stdout)
                self.plant("PORT = 8199\n")
                self.assertEqual(self.run_lint().returncode, 0, cls)

    def test_probe_in_a_new_file_outside_stack_is_red(self):
        self.plant(PROBES["owner_identity"], rel="deploy/zerank/new.sh")
        r = self.run_lint()
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("FAIL owner_identity: deploy/zerank/new.sh:1", r.stdout)

    def test_skips_loopback_noqa_md_tests_test_files_and_paths_outside_deploy(self):
        self.plant('U = "http://127.0.0.1:8199"\nP = "/home/ace/x"  # noqa: owner-value\n')
        self.plant(PROBES["owner_identity"], rel="deploy/stack/NOTES.md")
        self.plant(PROBES["host_literal"], rel="deploy/stack/tests/t.py")
        self.plant(PROBES["host_literal"], rel="deploy/zerank/test_x.py")
        self.plant(PROBES["host_literal"], rel="src/elsewhere.py")
        r = self.run_lint()
        self.assertEqual(r.returncode, 0, r.stdout)

    def test_two_hits_on_a_line_count_two(self):
        self.plant('A = "10.0.0.1 10.0.0.2"\n')
        r = self.run_lint("--json")
        fails = json.loads(r.stdout.rsplit("\nOWNER_VALUE_LINT", 1)[0])["fail"]
        self.assertEqual([(f["rule"], f["count"]) for f in fails], [("host_literal", 2)])

    def test_baseline_ratchets_down_only(self):
        self.plant('A = "10.0.0.1"\nB = "10.0.0.2"\n')
        self.write_cfg({"host_literal": {"deploy/stack/a.py": {"count": 2, "lines": [1, 2]}}})
        self.assertEqual(self.run_lint().returncode, 0)
        self.plant('A = "10.0.0.1"\nB = "10.0.0.2"\nC = "10.0.0.3"\n')
        r = self.run_lint()
        self.assertEqual(r.returncode, 1)
        self.assertIn("baseline 2", r.stdout)
        self.plant('A = "10.0.0.1"\n')
        r = self.run_lint()
        self.assertEqual(r.returncode, 0)
        self.assertIn("host_literal_baseline_stale", r.stdout)

    def test_a_baseline_in_one_class_does_not_cover_another(self):
        self.plant(PROBES["host_literal"] + PROBES["owner_identity"])
        self.write_cfg({"host_literal": {"deploy/stack/a.py": {"count": 1, "lines": [1]}}})
        r = self.run_lint()
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("FAIL owner_identity: deploy/stack/a.py:2", r.stdout)
        self.assertNotIn("FAIL host_literal", r.stdout)

    def test_allow_paths_need_a_reason_and_unknown_classes_are_refused(self):
        self.plant(PROBES["host_literal"], rel="deploy/stack/drill.toml")
        self.write_cfg({}, allow={"deploy/stack/drill.toml": "a drill host profile"})
        self.assertEqual(self.run_lint().returncode, 0)
        self.write_cfg({}, allow={"deploy/stack/drill.toml": "  "})
        r = self.run_lint()
        self.assertEqual(r.returncode, 2)
        self.assertIn("has no reason", r.stderr)
        self.write_cfg({"no_such_class": {}})
        r = self.run_lint()
        self.assertEqual(r.returncode, 2)
        self.assertIn("unknown class", r.stderr)

    def test_the_real_repo_is_green_against_its_committed_config(self):
        """The CI step itself: the tree must pass its own committed baseline."""
        r = subprocess.run([sys.executable, str(LINT)], capture_output=True, text=True, env=_env(), cwd=ROOT)
        self.assertEqual(r.returncode, 0, r.stdout[-3000:] + r.stderr)

    def test_committed_baseline_equals_todays_scan(self):
        """Counts were recorded at today's values: no class may carry a stale (too high) count."""
        cfg = ovl.load_config(CONFIG)
        found = ovl.scan(ROOT, cfg)
        now = {c: {p: v["count"] for p, v in d.items()} for c, d in ovl.baseline_of(found).items()}
        rec = {c: {p: v["count"] for p, v in d.items()} for c, d in cfg["baseline"].items()}
        self.assertEqual(rec, now)


if __name__ == "__main__":
    unittest.main()
