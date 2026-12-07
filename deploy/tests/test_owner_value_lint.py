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

    def test_site_dir_is_exempt_and_the_rest_of_stack_is_not(self):
        # the site roots: deploy/stack/site/ (refactor 4.1) and deploy/stack/hosts/ (before the move)
        self.plant(PROBES["host_literal"] + PROBES["secret_ref"], "deploy/stack/site/hosts/h.toml")
        self.plant(PROBES["secret_ref"], "deploy/stack/site/secrets.toml")
        r = self.run_lint()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("OWNER_VALUE_LINT=ok 0", r.stdout)
        self.plant(PROBES["secret_ref"], "deploy/stack/sitex/s.toml")
        r = self.run_lint()
        self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("secret_ref", r.stdout + r.stderr)

    def test_every_class_has_a_probe(self):
        self.assertEqual(set(PROBES), set(ovl.CLASSES))

    def test_a_planted_probe_per_class_is_red_then_green_after_removal(self):
        for cls, line in PROBES.items():
            with self.subTest(cls=cls):
                self.plant(line)
                r = self.run_lint()
                self.assertEqual(r.returncode, 1, f"{cls}: {r.stdout}")
                self.assertRegex(r.stdout, rf"FAIL {cls}: {cls} total \d+ hit\(s\), baseline total 0 \(over its row: "
                                           rf"deploy/stack/a\.py \d+/0\)")
                self.plant("PORT = 8199\n")
                self.assertEqual(self.run_lint().returncode, 0, cls)

    def test_probe_in_a_new_file_outside_stack_is_red(self):
        self.plant(PROBES["owner_identity"], rel="deploy/zerank/new.sh")
        r = self.run_lint()
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("FAIL owner_identity: owner_identity total 1 hit(s), baseline total 0 (over its row: "
                      "deploy/zerank/new.sh 1/0)", r.stdout)

    def test_skips_loopback_noqa_md_tests_test_files_and_paths_outside_deploy(self):
        self.plant('U = "http://127.0.0.1:8199"\nP = "/home/ace/x"  # noqa: owner-value\n')
        self.write_cfg({"noqa": {"deploy/stack/a.py": {"count": 1, "lines": [2]}}})
        self.plant(PROBES["owner_identity"], rel="deploy/stack/NOTES.md")
        self.plant(PROBES["host_literal"], rel="deploy/stack/tests/t.py")
        self.plant(PROBES["host_literal"], rel="deploy/zerank/test_x.py")
        self.plant(PROBES["host_literal"], rel="src/elsewhere.py")
        r = self.run_lint()
        self.assertEqual(r.returncode, 0, r.stdout)

    def test_two_hits_on_a_line_count_two(self):
        self.plant('A = "10.0.0.1 10.0.0.2"\n')
        r = self.run_lint("--json")
        fails = json.loads(r.stdout)["fail"]           # stdout is the JSON alone; the status line is on stderr
        self.assertEqual([(f["rule"], f["count"]) for f in fails], [("host_literal", 2)])
        self.assertIn("OWNER_VALUE_LINT=fail 1", r.stderr)

    def test_baseline_ratchets_down_only(self):
        self.plant('A = "10.0.0.1"\nB = "10.0.0.2"\n')
        self.write_cfg({"host_literal": {"deploy/stack/a.py": {"count": 2, "lines": [1, 2]}}})
        self.assertEqual(self.run_lint().returncode, 0)
        self.plant('A = "10.0.0.1"\nB = "10.0.0.2"\nC = "10.0.0.3"\n')
        r = self.run_lint()
        self.assertEqual(r.returncode, 1)
        self.assertIn("host_literal total 3 hit(s), baseline total 2", r.stdout)
        self.plant('A = "10.0.0.1"\n')
        r = self.run_lint()
        self.assertEqual(r.returncode, 0)
        self.assertIn("host_literal_baseline_stale", r.stdout)
        self.assertIn("lower the count to 1", r.stdout)

    def test_git_config_set_forms_are_a_commit_author_hit(self):
        for line in ('git config user.name bot\n', 'git config --global user.email bot@x.y\n',
                     '_git(r, "config", "user.email", "t@t")\n'):
            with self.subTest(line=line):
                self.plant(line)
                r = self.run_lint()
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertIn("FAIL nightly_import: nightly_import total 1 ", r.stdout)
        for line in ('git config user.name "$NAME"\n', 'git config --get user.email || true\n',
                     'n=$(git config user.name)\n'):
            with self.subTest(line=line):
                self.plant(line)
                self.assertEqual(self.run_lint().returncode, 0, line)

    def test_noqa_lines_are_their_own_ratchet_row(self):
        self.plant('P = "/home/x/y"  # noqa: owner-value\n')
        r = self.run_lint()
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("FAIL noqa: noqa total 1 ", r.stdout)
        self.assertNotIn("FAIL host_literal", r.stdout)
        self.write_cfg({"noqa": {"deploy/stack/a.py": {"count": 1, "lines": [1]}}})
        self.assertEqual(self.run_lint().returncode, 0)

    def test_a_baseline_in_one_class_does_not_cover_another(self):
        self.plant(PROBES["host_literal"] + PROBES["owner_identity"])
        self.write_cfg({"host_literal": {"deploy/stack/a.py": {"count": 1, "lines": [1]}}})
        r = self.run_lint()
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("FAIL owner_identity: owner_identity total 1 ", r.stdout)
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


class BaseOwnsBaseline(unittest.TestCase):
    """PR mode (card t_da464095): a base repo on master and a head clone of it; the lint runs in the head with
    --base-ref origin/master, as the PR job does. The base's deploy/owner_value_lint.json owns the counts."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = Path(self.tmp.name)
        self.base, self.head = t / "base", t / "head"
        (self.base / "deploy" / "stack").mkdir(parents=True)
        self.real = json.loads(CONFIG.read_text())
        (self.base / "deploy" / "stack" / "a.py").write_text('A = "10.0.0.1"\nB = "10.0.0.2"\n')
        self.cfg_at(self.base, {"host_literal": {"deploy/stack/a.py": {"count": 2, "lines": [1, 2]}}})
        git(self.base, "init", "-q", "-b", "master")
        git(self.base, "add", "-A")
        git(self.base, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base")
        subprocess.run(["git", "clone", "-q", str(self.base), str(self.head)], check=True, capture_output=True,
                       env=_env())

    def tearDown(self):
        self.tmp.cleanup()

    def cfg_at(self, repo, baseline):
        (repo / "deploy" / "owner_value_lint.json").write_text(
            json.dumps({"patterns": self.real["patterns"], "baseline": baseline, "allow_paths": {}}))

    def plant(self, text, rel="deploy/stack/a.py"):
        p = self.head / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)

    def run_pr(self, base_ref="origin/master"):
        git(self.head, "add", "-A")
        return subprocess.run([sys.executable, str(LINT), "--repo", str(self.head),
                               "--config", str(self.head / "deploy" / "owner_value_lint.json"),
                               "--base-ref", base_ref],
                              capture_output=True, text=True, env=_env())

    def test_a_pr_that_adds_a_hit_and_raises_its_own_count_fails(self):
        """Red-first case 1 (finding d7c79dd3093b): the head's own file cannot raise the count."""
        self.plant('A = "10.0.0.1"\nB = "10.0.0.2"\nC = "10.0.0.3"\n')
        self.cfg_at(self.head, {"host_literal": {"deploy/stack/a.py": {"count": 3, "lines": [1, 2, 3]}}})
        r = self.run_pr()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("FAIL host_literal_total_raised: deploy/owner_value_lint.json: host_literal total raised "
                      "2 -> 3", r.stdout)
        self.assertIn("FAIL host_literal: host_literal total 3 hit(s), baseline total 2", r.stdout)

    def test_a_cleanup_pr_that_removes_a_hit_passes_without_editing_the_baseline(self):
        """Red-first case 2 (finding de52c29c79ad): below the base's count passes and says what to lower it to."""
        self.plant('A = "10.0.0.1"\n')
        r = self.run_pr()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("lower the count to 1", r.stdout)
        self.cfg_at(self.head, {"host_literal": {"deploy/stack/a.py": {"count": 1, "lines": [1]}}})
        self.assertEqual(self.run_pr().returncode, 0)

    def test_moving_a_counted_file_passes_with_or_without_editing_the_rows(self):
        """Red-first (operator 13:01): the gate is the class TOTAL, so a move or rename of a counted file passes."""
        (self.head / "deploy" / "stack" / "a.py").unlink()
        self.plant('A = "10.0.0.1"\nB = "10.0.0.2"\n', rel="deploy/zerank/moved.py")
        r = self.run_pr()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.cfg_at(self.head, {"host_literal": {"deploy/zerank/moved.py": {"count": 2, "lines": [1, 2]}}})
        r = self.run_pr()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_a_new_row_that_raises_the_class_total_fails(self):
        self.plant('X = "10.0.0.9"\n', rel="deploy/zerank/n.sh")
        rows = {"deploy/stack/a.py": {"count": 2, "lines": [1, 2]}}
        self.cfg_at(self.head, {"host_literal": {**rows, "deploy/zerank/n.sh": {"count": 1, "lines": [1]}}})
        r = self.run_pr()
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("FAIL host_literal_total_raised: deploy/owner_value_lint.json: host_literal total raised "
                      "2 -> 3", r.stdout)

    def test_an_added_pattern_passes_and_its_hits_must_fit_the_head_total(self):
        """Tightening is allowed; the head's own file must then hold on the head's tree (master green after merge)."""
        pats = {**self.real["patterns"], "owner_identity": self.real["patterns"]["owner_identity"] + ["zz-new-zz"]}
        cfg = {"patterns": pats, "allow_paths": {},
               "baseline": {"host_literal": {"deploy/stack/a.py": {"count": 2, "lines": [1, 2]}}}}
        (self.head / "deploy" / "owner_value_lint.json").write_text(json.dumps(cfg))
        r = self.run_pr()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.plant('Z = "zz-new-zz"\n', rel="deploy/zerank/z.sh")
        r = self.run_pr()
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("FAIL owner_identity: head config: owner_identity total 1 hit(s), baseline total 0", r.stdout)

    def test_a_duplicated_pattern_counts_once_in_the_pr_and_on_master(self):
        """Prism 1f20d1af1581: a pattern listed twice must not double its hits once the head's file is the base."""
        pats = {**self.real["patterns"],
                "host_literal": self.real["patterns"]["host_literal"] + self.real["patterns"]["host_literal"][:1]}
        cfg = {"patterns": pats, "allow_paths": {},
               "baseline": {"host_literal": {"deploy/stack/a.py": {"count": 2, "lines": [1, 2]}}}}
        (self.head / "deploy" / "owner_value_lint.json").write_text(json.dumps(cfg))
        r = self.run_pr()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        git(self.head, "add", "-A")
        r = subprocess.run([sys.executable, str(LINT), "--repo", str(self.head),
                            "--config", str(self.head / "deploy" / "owner_value_lint.json")],
                           capture_output=True, text=True, env=_env())
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("INFO host_literal: 2 hit(s) in 1 file(s)", r.stdout)

    def test_a_pr_cannot_drop_a_base_pattern(self):
        self.plant('A = "10.0.0.1"\nB = "10.0.0.2"\nC = "10.0.0.3"\n')
        cfg = {"patterns": {**self.real["patterns"], "host_literal": ["no-such-thing-zz"]},
               "baseline": {"host_literal": {"deploy/stack/a.py": {"count": 2}}}, "allow_paths": {}}
        (self.head / "deploy" / "owner_value_lint.json").write_text(json.dumps(cfg))
        r = self.run_pr()
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("FAIL host_literal: host_literal total 3 hit(s), baseline total 2", r.stdout)

    def test_dropping_a_base_pattern_fails_even_with_no_overage(self):
        """Prism 826895919a79: a removal must fail in the PR, not only be restored for this one scan."""
        cfg = {"patterns": {**self.real["patterns"], "host_literal": ["no-such-thing-zz"]},
               "baseline": {"host_literal": {"deploy/stack/a.py": {"count": 2}}}, "allow_paths": {}}
        (self.head / "deploy" / "owner_value_lint.json").write_text(json.dumps(cfg))
        r = self.run_pr()
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("FAIL host_literal_pattern_dropped: deploy/owner_value_lint.json: drops a host_literal "
                      "pattern", r.stdout)

    def test_an_allow_path_added_by_the_pr_does_not_exempt_the_file(self):
        """Prism d5d86fc976fc: the head's allow_paths cannot take a file out of the base-owned ratchet."""
        self.plant('X = "10.0.0.9"\n', rel="deploy/zerank/n.sh")
        cfg = {"patterns": self.real["patterns"], "allow_paths": {"deploy/zerank/n.sh": "trust me"},
               "baseline": {"host_literal": {"deploy/stack/a.py": {"count": 2, "lines": [1, 2]}}}}
        (self.head / "deploy" / "owner_value_lint.json").write_text(json.dumps(cfg))
        r = self.run_pr()
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("FAIL host_literal: host_literal total 3 hit(s), baseline total 2 (over its row: "
                      "deploy/zerank/n.sh 1/0)", r.stdout)
        self.assertIn("allow_paths adds deploy/zerank/n.sh", r.stdout)

    def test_a_base_without_the_file_is_the_first_landing(self):
        git(self.base, "rm", "-q", "deploy/owner_value_lint.json")
        git(self.base, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "no cfg")
        git(self.head, "fetch", "-q", "origin")
        self.plant('A = "10.0.0.1"\nB = "10.0.0.2"\nC = "10.0.0.3"\n')
        self.cfg_at(self.head, {"host_literal": {"deploy/stack/a.py": {"count": 3, "lines": [1, 2, 3]}}})
        r = self.run_pr()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("first landing", r.stderr)

    def test_an_unknown_base_ref_is_an_error_not_a_first_landing(self):
        r = self.run_pr(base_ref="origin/no-such-branch")
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertIn("not found", r.stderr)


if __name__ == "__main__":
    unittest.main()
