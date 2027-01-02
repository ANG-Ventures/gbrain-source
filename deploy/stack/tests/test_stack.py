"""deploy/stack/tests/test_stack.py: static contract of the gbrain compose stack (card t_ab2fcba3).

  python3 -m pytest deploy/stack/tests -q        (stdlib + pytest; docker optional: the compose check skips without it)

Pins what the proof relied on, so a later edit cannot silently break it:
  - the crontab and gbrainjob's JOBS table agree line for line, and every job has a script
  - every compose secret is a schema [[file]] and the reverse (render writes exactly what compose mounts)
  - render is deterministic and fails closed (a <placeholder> pin, a missing 1P value), never prints a value
  - the rendered config.json is the live ~/gbrain/.gbrain/config.json with only the reranker URL moved in-stack
  - `docker compose config` accepts the rendered env for every host profile
"""
from __future__ import annotations

import argparse
import importlib.machinery
import importlib.util
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
import tomllib
import urllib.error
from pathlib import Path

import pytest

STACK = Path(__file__).resolve().parents[1]
FAKE_OP = """#!/bin/sh
case "$1" in
  *notesPlain) printf 'NAS_SSH_KEY_B64=a2V5Cg==\\nNAS_KNOWN_HOSTS_B64=a2gK\\nTUNNEL_SSH_KEY_B64=a2V5Cg==\\nTUNNEL_KNOWN_HOSTS_B64=a2gK\\n' ;;
  *MISSING*) echo "op-cached-read ERROR: not found" >&2; exit 1 ;;
  *) printf 'SECRETVALUE-%s' "$(printf %s "$1" | cksum | cut -d' ' -f1)" ;;
esac
"""


def load(name: str, path: Path):
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    spec = importlib.util.spec_from_loader(name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


gbrainjob = load("gbrainjob", STACK / "cron" / "gbrainjob")
gbrainctl = load("gbrainctl", STACK / "gbrainctl")


def test_crontab_matches_jobs_table():
    lines = [l.split() for l in (STACK / "cron" / "crontab").read_text().splitlines()
             if l.strip() and not l.startswith("#")]
    tab = {l[7]: " ".join(l[:5]) for l in lines}
    assert all(l[5:7] == ["gbrainjob", "tick"] for l in lines)
    assert tab == {j: s["cron"] for j, s in gbrainjob.JOBS.items()}
    for j in gbrainjob.JOBS:
        assert (STACK / "cron" / "jobs" / f"{j}.sh").is_file(), j


def test_compose_secrets_equal_schema_files():
    schema = tomllib.loads((STACK / "env.schema.toml").read_text())
    files = {f["path"] for f in schema["file"]}
    compose = (STACK / "docker-compose.yaml").read_text()
    top = compose.split("\nsecrets:\n", 1)[1].split("\nvolumes:\n", 1)[0]
    declared = set(re.findall(r"^  ([a-z0-9.-]+):$", top, re.M))
    paths = set(re.findall(r"file: \./secrets/([a-z0-9.-]+)", top))
    # t_d1a377fd: the door key is the one file only the host overlays declare, as openai-key
    for host in ("studio", "nas-fleet"):
        overlay = (STACK / f"docker-compose.{host}.yaml").read_text().split("\nsecrets:\n", 1)[1]
        assert re.findall(r"file: \./secrets/([a-z0-9.-]+)", overlay) == ["openai-door-key"]
    assert declared == paths == files - {"openai-door-key"}


@pytest.fixture()
def fake_op(tmp_path, monkeypatch):
    p = tmp_path / "op"
    p.write_text(FAKE_OP)
    p.chmod(0o755)
    monkeypatch.setenv("GBRAINCTL_OP_READER", str(p))
    monkeypatch.setenv("HOME", str(tmp_path / "home"))      # render mkdirs the host's receipts dirs under ~
    return p


def render(host: str, stack: Path, capsys, extra=()):
    rc = gbrainctl.main(["render", "--host-file", str(STACK / "site" / "hosts" / f"{host}.toml"), "--stack-dir", str(stack),
                         *extra])
    return rc, capsys.readouterr()


def test_render_proof_is_deterministic_and_secret_free_on_stdout(tmp_path, fake_op, capsys):
    rc, out = render("studio-proof", tmp_path, capsys)
    assert rc == 0 and "RENDER=ok host=studio-proof" in out.out
    assert "SECRETVALUE" not in out.out + out.err
    env1 = (tmp_path / ".env").read_bytes()
    rc, out = render("studio-proof", tmp_path, capsys)
    assert rc == 0 and "changed=0" in out.out
    assert (tmp_path / ".env").read_bytes() == env1
    assert oct((tmp_path / ".env").stat().st_mode & 0o777) == "0o600"
    assert (tmp_path / "secrets" / "tunnel-ssh-key").read_bytes() == b""      # feature off -> empty, no 1P read
    assert (tmp_path / "secrets" / "openai-door-key").read_text().startswith("SECRETVALUE-")


def test_render_studio_tunnel_and_nas_files_are_decoded(tmp_path, fake_op, capsys):
    h = (STACK / "site" / "hosts" / "studio.toml").read_text()
    if "<" in h.split("revision", 1)[1].split("\n", 1)[0]:
        pinned = re.sub(r'(revision\s*=\s*)"[^"]*"', r'\1"' + "a" * 40 + '"', h)
        pinned = re.sub(r'(_image\s*=\s*"gbrain-[a-z]+:)[^"]*"', r'\1aaaaaaaaaaaa-arm64"', pinned)
        hf = tmp_path / "studio.toml"
        hf.write_text(pinned)
        rc = gbrainctl.main(["render", "--host-file", str(hf), "--stack-dir", str(tmp_path / "s")])
        stack = tmp_path / "s"
    else:
        rc, _ = render("studio", tmp_path / "s", capsys)
        stack = tmp_path / "s"
    assert rc == 0
    assert (stack / "secrets" / "tunnel-ssh-key").read_bytes() == b"key\n"
    assert (stack / "secrets" / "nas-known-hosts").read_bytes() == b"kh\n"
    assert "COMPOSE_PROFILES=tunnel\n" in (stack / ".env").read_text()


def test_render_refuses_placeholder_pin(tmp_path, fake_op, capsys):
    h = (STACK / "site" / "hosts" / "studio-proof.toml").read_text()
    bad = re.sub(r'(revision\s*=\s*)"[^"]*"', r'\1"<merge sha>"', h)
    hf = tmp_path / "bad.toml"
    hf.write_text(bad)
    with pytest.raises(SystemExit) as e:
        gbrainctl.main(["render", "--host-file", str(hf), "--stack-dir", str(tmp_path / "s")])
    assert e.value.code == 2
    assert "GBRAIN_REVISION" in capsys.readouterr().err


def alt_site(tmp_path, monkeypatch, secrets_text: str) -> None:
    """A copy of the site whose secrets.toml is `secrets_text` (the host profiles stay the checkout's)."""
    site = tmp_path / "site"
    site.mkdir()
    (site / "site.toml").write_text((STACK / "site" / "site.toml").read_text())
    (site / "secrets.toml").write_text(secrets_text)
    monkeypatch.setattr(gbrainctl, "SITE", site)


def test_render_fails_closed_on_missing_required_secret(tmp_path, fake_op, capsys, monkeypatch):
    secrets = (STACK / "site" / "secrets.toml").read_text().replace("gnac5zdoiqchj7spumvzlvosgi", "MISSING")
    alt_site(tmp_path, monkeypatch, secrets)
    with pytest.raises(SystemExit):
        render("studio-proof", tmp_path / "s", capsys)
    err = capsys.readouterr().err
    assert "secrets/openai-door-key" in err and "SECRETVALUE" not in err


def test_render_fails_closed_on_a_secret_the_site_does_not_map(tmp_path, fake_op, capsys, monkeypatch):
    secrets = re.sub(r"(?m)^openai-door-key\s*=.*\n", "", (STACK / "site" / "secrets.toml").read_text())
    alt_site(tmp_path, monkeypatch, secrets)
    with pytest.raises(SystemExit):
        render("studio-proof", tmp_path / "s", capsys)
    err = capsys.readouterr().err
    assert "secrets/openai-door-key: secret 'openai-door-key' has no reference in" in err and "secrets.toml" in err
    assert not (tmp_path / "s" / ".env").exists()


def test_config_json_is_live_config_with_instack_reranker(tmp_path, fake_op, capsys):
    render("studio-proof", tmp_path, capsys)
    cfg = json.loads((tmp_path / "secrets" / "config.json").read_text())
    assert cfg == {"engine": "postgres", "embedding_model": "openai:text-embedding-3-large",
                   "embedding_dimensions": 1536, "schema_pack": "gbrain-base-v2", "mcp": {"publish_skills": True},
                   "self_upgrade": {"mode": "off", "mode_prompted": True},
                   "link_resolution": {"global_basename": True},
                   "provider_base_urls": {"llama-server-reranker": "http://rerank-proxy:18085/v1"}}


def test_compose_refuses_global_flag_and_unrendered_env(tmp_path, capsys):
    (tmp_path / ".env").write_text("FOO=1\n")
    with pytest.raises(SystemExit):
        gbrainctl.main(["compose", "--host", "studio-proof", "--stack-dir", str(tmp_path), "--", "-p", "x", "ps"])
    with pytest.raises(SystemExit):
        gbrainctl.main(["compose", "--host", "studio-proof", "--stack-dir", str(tmp_path), "--", "ps"])
    assert "not a rendered file" in capsys.readouterr().err


def test_up_refuses_prod_without_allow_prod(tmp_path, capsys):
    with pytest.raises(SystemExit) as e:
        gbrainctl.main(["up", "--host-file", str(STACK / "site" / "hosts" / "studio.toml"), "--stack-dir", str(tmp_path)])
    assert e.value.code == 3


@pytest.mark.skipif(shutil.which("docker") is None, reason="docker not installed")
@pytest.mark.parametrize("host", ["studio-proof"])
def test_compose_config_accepts_rendered_env(tmp_path, fake_op, capsys, host):
    stack = tmp_path / "stack"
    shutil.copytree(STACK, stack, ignore=shutil.ignore_patterns("tests", "__pycache__"))
    render(host, stack, capsys)
    h = tomllib.loads((STACK / "site" / "hosts" / f"{host}.toml").read_text())
    argv = gbrainctl.compose_argv({**h, "_file": host}, stack) + ["config", "-q"]
    r = subprocess.run(argv, capture_output=True, text=True)
    if "docker compose" in r.stderr and "not a docker command" in r.stderr:
        pytest.skip("docker compose plugin missing")
    assert r.returncode == 0, r.stderr[-400:]


DOOR_URL = "http://host.docker.internal:18829/c/gbrain/v1"


@pytest.mark.skipif(shutil.which("docker") is None, reason="docker not installed")
@pytest.mark.parametrize("host", ["studio", "studio-proof", "nas-fleet", "nas-stores"])
def test_embeddings_door_url_and_key_move_together(tmp_path, fake_op, capsys, host):
    # t_d1a377fd, t_075a5528: every profile gets the door's URL and the door's key, both from its host overlay
    stack = tmp_path / "stack"
    shutil.copytree(STACK, stack, ignore=shutil.ignore_patterns("tests", "__pycache__"))
    assert render(host, stack, capsys)[0] == 0
    h = tomllib.loads((STACK / "site" / "hosts" / f"{host}.toml").read_text())
    r = subprocess.run(gbrainctl.compose_argv({**h, "_file": host}, stack)
                       + ["--profile", "promoted", "config", "--format", "json"], capture_output=True, text=True)
    if _no_compose(r.stderr):
        pytest.skip("docker compose plugin missing")
    assert r.returncode == 0, r.stderr[-400:]
    cfg = json.loads(r.stdout)
    # the door is on the host's loopback: on the NAS guests (Linux) a relay on docker's bridge address leads there
    relay = cfg["services"].get("door-relay")
    assert (relay is not None) == (host in ("nas-fleet", "nas-stores"))
    if relay:
        assert relay["network_mode"] == "host" and not relay.get("ports")
        script, = relay["command"]
        assert "ip -4 addr show docker0" in script and '[ -n "$$a" ] ||' in script   # an empty bind= is every address
        for port, only in (("18829", ""), ("$$r", "range=$$a/12,")):   # $$r, the Claude relay, asks for no key
            assert f"{{ socat TCP-LISTEN:{port},bind=$$a,{only}reuseaddr,reuseport,fork TCP4:localhost:{port}; kill 1; }} &" in script
        assert script.count("socat ") == 2 and script.endswith(" wait")    # either listener's end ends the container
        anthropic = cfg["services"]["server"]["environment"]["ANTHROPIC_BASE_URL"]
        assert anthropic == relay["environment"]["RELAY_URL"] == "http://host.docker.internal:18810/v1"
        port = subprocess.run(["sh", "-c", "r=${RELAY_URL##*:}; r=${r%%/*}; echo $r"], env={"RELAY_URL": anthropic},
                              capture_output=True, text=True).stdout
        assert port == "18810\n" and "r=$${RELAY_URL##*:}; r=$${r%%/*};" in script
    for name in ("server", "cron"):
        env = cfg["services"][name]["environment"]
        assert env.get("OPENAI_BASE_URL") == DOOR_URL
        assert "ANTHROPIC_BASE_URL" in env   # the overlay merges, it does not replace
        assert "openai-key" in {s["source"] for s in cfg["services"][name]["secrets"]}
        assert ("door-relay" in cfg["services"][name]["depends_on"]) == bool(relay)
        assert "postgres" in cfg["services"][name]["depends_on"]
    mounted = Path(cfg["secrets"]["openai-key"]["file"])
    assert mounted.name == "openai-door-key"
    refs = tomllib.loads((STACK / "site" / "secrets.toml").read_text())["refs"]
    assert mounted.read_text() == subprocess.run([str(fake_op), refs["openai-door-key"]], capture_output=True, text=True).stdout


@pytest.mark.skipif(shutil.which("docker") is None, reason="docker not installed")
def test_compose_config_accepts_pre_site_render(tmp_path, fake_op, capsys):
    # a .env rendered before refactor 4.1 has no GBRAIN_IMPORT_ROOTS; compose must still load it for EVERY service
    # selection, or every compose verb (a swap's fence and its undo included) fails until a re-render. Only
    # jobs/nightly-sync.sh refuses it.
    stack = _pre_site_stack(tmp_path, capsys)
    h = tomllib.loads((STACK / "site" / "hosts" / "studio-proof.toml").read_text())
    argv = gbrainctl.compose_argv({**h, "_file": "studio-proof"}, stack)
    r = subprocess.run(argv + ["config", "--services"], capture_output=True, text=True)
    if _no_compose(r.stderr):
        pytest.skip("docker compose plugin missing")
    assert r.returncode == 0, r.stderr[-400:]
    services = r.stdout.split()
    assert "postgres" in services and "cron" in services, services
    for sel in [[]] + [[s] for s in services]:
        r = subprocess.run(argv + ["config", "-q", *sel], capture_output=True, text=True)
        assert r.returncode == 0, (sel, r.stderr[-400:])


def _no_compose(stderr: str) -> bool:
    """docker without its compose plugin (e.g. a Mac whose plugin lives under the real HOME, which fake_op replaces)"""
    return "not a docker command" in stderr or "unknown flag: --project-directory" in stderr


def _pre_site_stack(tmp_path, capsys, drop=("GBRAIN_IMPORT_ROOTS",)):
    """A stack dir rendered by this checkout, minus the keys a render of the previous release did not write."""
    stack = tmp_path / "stack"
    shutil.copytree(STACK, stack, ignore=shutil.ignore_patterns("tests", "__pycache__"))
    render("studio-proof", stack, capsys)
    env = stack / ".env"
    lines = env.read_text().splitlines(keepends=True)
    kept = [ln for ln in lines if ln.split("=", 1)[0] not in drop]
    assert len(kept) == len(lines) - len(drop)
    env.write_text("".join(kept))
    return stack


@pytest.mark.skipif(shutil.which("docker") is None, reason="docker not installed")
@pytest.mark.parametrize("drop,ok", [(("GBRAIN_IMPORT_ROOTS",), True), (("GBRAIN_PG_PORT",), False)])
def test_swap_config_verb_refuses_an_env_compose_cannot_load(tmp_path, fake_op, capsys, drop, ok):
    # the swap preflight's per-host check (gbrain_swap.v_config): read-only `compose config -q`
    sys.path.insert(0, str(STACK))
    import gbrain_swap as SW
    stack = _pre_site_stack(tmp_path, capsys, drop)
    h = gbrainctl.load_host(None, str(STACK / "site" / "hosts" / "studio-proof.toml"))
    L = SW.Local({**h, "stack_dir": str(stack)})
    r = subprocess.run(gbrainctl.compose_argv(L.host, stack) + ["version"], capture_output=True, text=True,
                       env=gbrainctl.clean_env())
    if _no_compose(r.stderr):
        pytest.skip("docker compose plugin missing")
    if ok:
        assert SW.v_config(L, None) == {"roles": ["none"]}
    else:
        with pytest.raises(SW.StepFail, match="compose config.*GBRAIN_PG_PORT"):
            SW.v_config(L, None)


# ---- refactor 4.1 round 4 (independent read t_919f2531): the preflight validates the roles the hosts will HAVE --------
@pytest.mark.skipif(shutil.which("docker") is None, reason="docker not installed")
def test_swap_config_refuses_old_primary_missing_the_standby_overlay(tmp_path, fake_op, capsys):
    # the reader's case: the old primary's profile does not list docker-compose.standby.yaml, the fence adds it
    # (ROLE=standby). With the file gone, the preflight passed and the fence then stopped server, cron and postgres
    # before compose rejected the demotion. Now `_config --become standby` refuses first.
    sys.path.insert(0, str(STACK))
    import gbrain_swap as SW
    stack = _pre_site_stack(tmp_path, capsys, ())
    (stack / gbrainctl.STANDBY_OVERLAY).unlink()
    h = gbrainctl.load_host(None, str(STACK / "site" / "hosts" / "studio-proof.toml"))
    L = SW.Local({**h, "stack_dir": str(stack)})
    r = subprocess.run(gbrainctl.compose_argv(L.host, stack) + ["version"], capture_output=True, text=True,
                       env=gbrainctl.clean_env())
    if _no_compose(r.stderr):
        pytest.skip("docker compose plugin missing")
    with pytest.raises(SW.StepFail, match=r"ROLE=standby .*docker-compose\.standby\.yaml"):
        SW.v_config(L, argparse.Namespace(become="standby"))
    assert SW.v_config(L, None) == {"roles": ["none"]}       # the role it has now still loads


@pytest.mark.skipif(shutil.which("docker") is None, reason="docker not installed")
def test_swap_config_refuses_a_render_without_a_mounted_secret(tmp_path, fake_op, capsys):
    # Prism 3354a28a5571: `compose config` never opens a secret file, so a nas-fleet render from before the door key
    # passed the preflight and the promoted server then failed on its mount, with the Studio already fenced
    sys.path.insert(0, str(STACK))
    import gbrain_swap as SW
    stack = tmp_path / "stack"
    shutil.copytree(STACK, stack, ignore=shutil.ignore_patterns("tests", "__pycache__"))
    assert render("nas-fleet", stack, capsys)[0] == 0
    h = gbrainctl.load_host(None, str(STACK / "site" / "hosts" / "nas-fleet.toml"))
    L = SW.Local({**h, "stack_dir": str(stack)})
    r = subprocess.run(gbrainctl.compose_argv(L.host, stack) + ["version"], capture_output=True, text=True,
                       env=gbrainctl.clean_env())
    if _no_compose(r.stderr):
        pytest.skip("docker compose plugin missing")
    a = argparse.Namespace(become="primary")
    assert SW.v_config(L, a) == {"roles": ["none", "primary"]}
    (stack / "secrets" / "openai-door-key").unlink()
    with pytest.raises(SW.StepFail, match=r"not rendered: \S*secrets/openai-door-key .*gbrainctl render"):
        SW.v_config(L, a)


@pytest.mark.parametrize("now,become", [(None, "standby"), ("primary", "standby"), ("standby", "primary"),
                                        (None, "primary")])
def test_swap_config_validates_the_actuators_file_sets(tmp_path, monkeypatch, now, become):
    # one source: v_config composes exactly G.files_for_role for the role now (the undo) and the role --become names,
    # the same function compose_files (fence, promote, start, unfence) reads ROLE through
    sys.path.insert(0, str(STACK))
    import gbrain_swap as SW
    h = gbrainctl.load_host(None, str(STACK / "site" / "hosts" / "studio-proof.toml"))
    if now:
        (tmp_path / "ROLE").write_text(now + "\n")
    L = SW.Local({**h, "stack_dir": str(tmp_path)})
    seen = []
    monkeypatch.setattr(L, "compose", lambda *a, files=None, **k: seen.append(files) or
                        subprocess.CompletedProcess(a, 0, "{}", ""))
    SW.v_config(L, argparse.Namespace(become=become))
    assert seen == [gbrainctl.files_for_role(h, now), gbrainctl.files_for_role(h, become)]
    assert seen[0] == gbrainctl.compose_files(h, tmp_path)
    (tmp_path / "ROLE").write_text(become + "\n")
    assert seen[1] == gbrainctl.compose_files(h, tmp_path)   # what the actuator composes after it writes ROLE


# ---- round 1 (Apollo send-back 2026-11-21): the prod guard covers every compose verb ---------------------------
FAKE_DOCKER = """#!/bin/sh
# gbrainctl runs docker with a clean env (PATH, HOME), so the fake reads its knobs from files beside it:
# records argv in docker.log; `compose ... ps` prints ps-rows and exits ps-rc; `inspect` prints label
d=$(dirname "$0")
printf '%s\\n' "$*" >> "$d/docker.log"
case "$*" in
  inspect*) cat "$d/label" 2>/dev/null; echo ;;
  *" ps "*) cat "$d/ps-rows" 2>/dev/null; exit "$(cat "$d/ps-rc" 2>/dev/null || echo 0)" ;;
esac
"""


@pytest.fixture()
def prod_stack(tmp_path, monkeypatch):
    """A host file for the production project `gbrain`, a rendered-looking .env and a fake docker on PATH."""
    h = (STACK / "site" / "hosts" / "studio-proof.toml").read_text().replace('"gbrain-proof"', '"gbrain"', 1)
    assert 'compose_project = "gbrain"' in h
    hf = tmp_path / "prod.toml"
    hf.write_text(h)
    stack = tmp_path / "stack"
    stack.mkdir()
    (stack / ".env").write_text("# RENDERED by gbrainctl abc schema=def from hosts/studio-proof.toml; do not edit\n")
    bindir = tmp_path / "bin"
    bindir.mkdir()
    (bindir / "docker").write_text(FAKE_DOCKER)
    (bindir / "docker").chmod(0o755)
    monkeypatch.setenv("PATH", f"{bindir}:{os.environ['PATH']}")
    return hf, stack, bindir / "docker.log"


MUTATING = ["down", "stop", "rm", "restart", "kill", "up", "start", "exec", "run", "create", "pull", "build", "pause"]
READ_ONLY = ["ps", "config", "logs"]


@pytest.mark.parametrize("verb", MUTATING)
def test_compose_refuses_mutating_verb_on_prod_without_allow_prod(prod_stack, capsys, verb):
    hf, stack, log = prod_stack
    with pytest.raises(SystemExit) as e:
        gbrainctl.main(["compose", "--host-file", str(hf), "--stack-dir", str(stack), "--", verb])
    assert e.value.code == 3
    assert f"refusing `compose {verb}`" in capsys.readouterr().err
    assert not log.exists()                                    # docker never ran


@pytest.mark.parametrize("verb", MUTATING)
def test_compose_runs_mutating_verb_on_prod_with_allow_prod(prod_stack, verb):
    hf, stack, log = prod_stack
    rc = gbrainctl.main(["compose", "--host-file", str(hf), "--stack-dir", str(stack), "--allow-prod", "--", verb])
    compose = [ln for ln in log.read_text().split("\n") if ln.startswith("compose ")]   # after the fence guard's reads
    assert rc == 0 and compose[0].endswith(f" {verb}")


@pytest.mark.parametrize("verb", READ_ONLY)
@pytest.mark.parametrize("allow", [False, True])
def test_compose_read_only_verbs_need_no_allow_prod(prod_stack, verb, allow):
    hf, stack, log = prod_stack
    rc = gbrainctl.main(["compose", "--host-file", str(hf), "--stack-dir", str(stack)]
                        + (["--allow-prod"] if allow else []) + ["--", verb])
    assert rc == 0 and log.read_text().split("\n")[0].endswith(f" {verb}")


def test_compose_non_prod_project_needs_no_allow_prod(prod_stack, tmp_path):
    _, stack, log = prod_stack
    rc = gbrainctl.main(["compose", "--host-file", str(STACK / "site" / "hosts" / "studio-proof.toml"), "--stack-dir",
                         str(stack), "--", "down"])
    assert rc == 0 and "-p gbrain-proof" in log.read_text()


# ---- Prism 4cb1b0a15a94: status is not ok on an unlabelled image, a failed ps, or no containers ----------------
def _status(prod_stack, monkeypatch, capsys, rows, label, ps_rc=0):
    hf, stack, log = prod_stack
    (log.parent / "ps-rows").write_text(rows)
    (log.parent / "label").write_text(label)
    (log.parent / "ps-rc").write_text(str(ps_rc))
    rc = gbrainctl.main(["status", "--host-file", str(hf), "--stack-dir", str(stack)])
    return rc, capsys.readouterr().out


def test_status_ok_only_when_every_built_service_carries_the_pin(prod_stack, monkeypatch, capsys):
    pin = tomllib.loads((STACK / "site" / "hosts" / "studio-proof.toml").read_text())["revision"]
    rows = "gbrain-pg postgres pgvector Up\ngbrain-server-1 server gbrain-server:x Up\n"
    rc, out = _status(prod_stack, monkeypatch, capsys, rows, pin)
    assert rc == 0 and "STATUS=ok" in out
    rc, out = _status(prod_stack, monkeypatch, capsys, rows, "")          # unlabelled server image
    assert rc == 1 and "STATUS=drift" in out
    rc, out = _status(prod_stack, monkeypatch, capsys, "gbrain-door-relay-1 door-relay alpine/socat Up\n", "")   # upstream image
    assert rc == 0 and "STATUS=ok" in out
    rc, out = _status(prod_stack, monkeypatch, capsys, "", pin)           # no containers at all
    assert rc == 1 and "STATUS=drift" in out
    rc, out = _status(prod_stack, monkeypatch, capsys, "", pin, ps_rc=1)  # compose ps failed, no rows
    assert rc == 1 and "compose ps failed rc=1" in out


# ---- Prism 85fcff4bc647: an .mdx-only night is not "nothing new" ------------------------------------------------
@pytest.mark.parametrize("newfile,expect", [("vault/a.mdx", "skipped_audit_lock"), ("vault/a.md", "skipped_audit_lock"),
                                            (None, "nothing_new")])
def test_nightly_gate_counts_every_import_extension(tmp_path, newfile, expect):
    gb, st, lib = tmp_path / "gb", tmp_path / "state", tmp_path / "lib"
    (gb / "brain" / "vault").mkdir(parents=True)
    st.mkdir()
    lib.mkdir()
    shutil.copy(STACK / "cron" / "lib" / "import-exts.sh", lib)
    (lib / "audit_lock.py").write_text("import sys; sys.exit(75)\n")   # lock held: the run stops right after the gate
    old = gb / "brain" / "vault" / "old.md"
    old.write_text("x")
    stamp = st / "last-nightly-sync"
    stamp.write_text("")
    (st / "last-nightly-sync.roots").write_text(f"{2_000_000 * 10**9} vault\n")  # the same root list, for this stamp
    os.utime(old, (1_000_000, 1_000_000))
    os.utime(stamp, (2_000_000, 2_000_000))
    if newfile:
        (gb / "brain" / newfile).write_text("new")                  # mtime now: newer than the stamp
    env = {**os.environ, "GBRAIN_HOME": str(gb), "GBRAIN_STATE_DIR": str(st), "GBRAIN_CRON_LIB": str(lib),
           "GBRAIN_IMPORT_ROOTS": "vault"}
    r = subprocess.run(["bash", str(STACK / "cron" / "jobs" / "nightly-sync.sh")], env=env, capture_output=True,
                       text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    assert expect in r.stdout, r.stdout


# ---- reviewer c4b01593a8e6 (t_39181985): the fast path holds only for the root list the last import covered ----------
def _roots_night_env(tmp_path, roots):
    """A full nightly run with fakes: the audit lock is free, ingest-chunked logs the root it was given, extract is a
    no-op, and the brain is a git repo. Returns (env, brain, state dir, ingest log)."""
    gb, st, lib = tmp_path / "gb", tmp_path / "state", tmp_path / "lib"
    brain = gb / "brain"
    for d in ("vault", "topics"):
        (brain / d).mkdir(parents=True)
        f = brain / d / "old.md"
        f.write_text(d)
        os.utime(f, (1_000_000, 1_000_000))                          # every file is older than the stamp
    subprocess.run(["git", "init", "-q", str(brain)], check=True)
    st.mkdir()
    lib.mkdir()
    shutil.copy(STACK / "cron" / "lib" / "import-exts.sh", lib)
    (lib / "audit_lock.py").write_text("import sys; sys.exit(0)\n")
    ingest_log = tmp_path / "ingested"
    (lib / "ingest-chunked.sh").write_text(f'echo "$1" >> "{ingest_log}"\n')
    fake_gbrain = tmp_path / "gbrain"
    fake_gbrain.write_text("#!/bin/sh\nexit 0\n")
    fake_gbrain.chmod(0o755)
    stamp = st / "last-nightly-sync"
    stamp.write_text("")
    (st / "last-nightly-sync.roots").write_text(f"{2_000_000 * 10**9} vault\n")  # the last import covered vault only
    os.utime(stamp, (2_000_000, 2_000_000))
    env = {**os.environ, "GBRAIN_HOME": str(gb), "GBRAIN_STATE_DIR": str(st), "GBRAIN_CRON_LIB": str(lib),
           "GBRAIN_IMPORT_ROOTS": roots, "GBRAIN_BIN": str(fake_gbrain)}
    return env, brain, st, ingest_log


def _roots_night(env):
    return subprocess.run(["bash", str(STACK / "cron" / "jobs" / "nightly-sync.sh")], env=env, capture_output=True,
                          text=True)


def test_nightly_imports_an_added_root_of_only_old_files_then_takes_the_fast_path(tmp_path):
    env, brain, st, ingest_log = _roots_night_env(tmp_path, "vault,topics")
    r = _roots_night(env)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "nothing_new" not in r.stdout and '"roots_imported": 2' in r.stdout, r.stdout
    assert ingest_log.read_text().split() == [str(brain / "vault"), str(brain / "topics")]
    assert (st / "last-nightly-sync.roots").read_text().split() == [str((st / "last-nightly-sync").stat().st_mtime_ns),
                                                                     "vault", "topics"]
    ingest_log.unlink()
    r = _roots_night(env)                                                   # same list, nothing new: the fast path
    assert r.returncode == 0 and "nothing_new" in r.stdout, r.stdout + r.stderr
    assert not ingest_log.exists()



# ---- t_d5143888: the nightly import embedded ~4.2 USD inline while upkeep's daily cap read 1 USD -----------------------
def test_nightly_imports_without_embedding_then_embeds_within_the_daily_cap(tmp_path):
    env, brain, st, ingest_log = _roots_night_env(tmp_path, "vault")
    (st / "last-nightly-sync.roots").unlink()                         # a full pass
    lib = Path(env["GBRAIN_CRON_LIB"])
    (lib / "ingest-chunked.sh").write_text(f'echo "$1 no_embed=${{INGEST_NO_EMBED:-}}" >> "{ingest_log}"\n')
    calls = tmp_path / "gbrain-calls"
    out = {"step": {"name": "embed", "scope": "global", "status": "ok", "reason": "daily_cap_reached"},
           "embed": {"spent_today_usd": 0.99, "cap_usd": 1}, "left_usd": 0.01, "stale_chunks": 41000}
    Path(env["GBRAIN_BIN"]).write_text(f"#!/bin/sh\necho \"$*\" >> {calls}\n"
                                       f"case \"$*\" in 'maintain --embed-only --json') echo '{json.dumps(out)}' ;; esac\n")
    r = _roots_night(env)
    assert r.returncode == 0, r.stdout + r.stderr
    assert ingest_log.read_text().split() == [str(brain / "vault"), "no_embed=1"]
    assert calls.read_text().splitlines()[0] == "maintain --embed-only --json"   # before extract
    effect = json.loads(r.stdout.split("EFFECT ", 1)[1])
    assert effect["embed"] == "ok" and effect["embed_reason"] == "daily_cap_reached"
    assert (effect["embed_spent_today_usd"], effect["embed_cap_usd"], effect["embed_left_usd"],
            effect["embed_stale_chunks"]) == (0.99, 1, 0.01, 41000)
    assert effect["roots_imported"] == 1


def test_nightly_embed_failure_is_named_and_keeps_the_import(tmp_path):
    env, _, st, _ = _roots_night_env(tmp_path, "vault")
    (st / "last-nightly-sync.roots").unlink()
    Path(env["GBRAIN_BIN"]).write_text("#!/bin/sh\ncase \"$*\" in maintain*) exit 1 ;; esac\n")
    r = _roots_night(env)
    assert r.returncode == 0, r.stdout + r.stderr
    effect = json.loads(r.stdout.split("EFFECT ", 1)[1])
    assert effect["embed"] == "fail" and effect["embed_rc"] == 1 and effect["roots_imported"] == 1


def test_ingest_passes_no_embed_only_when_asked(tmp_path):
    for flag, want in (("1", "--no-embed"), ("", "")):
        d = tmp_path / (flag or "unset")
        d.mkdir()
        lib = d / "lib"
        lib.mkdir()
        for f in ("ingest-chunked.sh", "import-exts.sh"):
            shutil.copy(STACK / "cron" / "lib" / f, lib)
        root = d / "root"
        root.mkdir()
        fake = d / "fake-gbrain"
        fake.write_text(f'#!/bin/bash\necho "$*" >> {d}/args\n')
        fake.chmod(0o755)
        h = lib / "harness.sh"
        h.write_text('INGEST_CHUNKED_SOURCE_ONLY=1 . "$(dirname "$0")/ingest-chunked.sh"\n'
                     'db_engine() { echo postgres; }\nreadback() { echo "1 1"; }\nmain "$1"\n')
        env = {**os.environ, "GBRAIN_DIR": str(d), "GBRAIN_CMD": str(fake), "INGEST_LOG": str(d / "log"),
               "WATCHDOG_POLL_S": "0.1", "PASS_GAP_S": "0", "MAX_PASSES": "1", "INGEST_NO_EMBED": flag}
        r = subprocess.run(["bash", str(h), str(root)], env=env, capture_output=True, text=True, timeout=60)
        assert r.returncode == 0, r.stdout + r.stderr + (d / "log").read_text()
        assert (d / "args").read_text().strip() == f"import {root} {want}".strip()

def test_nightly_unchanged_root_list_takes_the_fast_path(tmp_path):
    env, _, st, ingest_log = _roots_night_env(tmp_path, "vault,absent")    # absent is configured, not present: not listed
    r = _roots_night(env)
    assert r.returncode == 0 and "nothing_new" in r.stdout, r.stdout + r.stderr
    assert not ingest_log.exists()


def test_nightly_stamp_without_a_root_record_is_a_full_pass(tmp_path):
    env, brain, st, ingest_log = _roots_night_env(tmp_path, "vault")
    (st / "last-nightly-sync.roots").unlink()                         # a stamp written before the record existed
    r = _roots_night(env)
    assert r.returncode == 0 and '"roots_imported": 1' in r.stdout, r.stdout + r.stderr
    assert ingest_log.read_text().split() == [str(brain / "vault")]
    assert (st / "last-nightly-sync.roots").read_text().split() == [str((st / "last-nightly-sync").stat().st_mtime_ns),
                                                                     "vault"]


def test_nightly_root_record_for_an_older_stamp_is_a_full_pass(tmp_path):
    # reviewer 0d8f05b261a2: the patched job records vault+topics; a rolled-back job (or the cutover stamp copy) then
    # moves the stamp past edits in both roots without touching the record. The record equals today's roots, but it
    # belongs to another stamp value: a full pass, not nothing_new with the topics edit never imported.
    env, brain, st, ingest_log = _roots_night_env(tmp_path, "vault,topics")
    assert _roots_night(env).returncode == 0
    record = (st / "last-nightly-sync.roots").read_text()
    ingest_log.unlink()
    for d in ("vault", "topics"):
        f = brain / d / "edit.md"
        f.write_text(d)
        os.utime(f, (3_000_000, 3_000_000))
    os.utime(st / "last-nightly-sync", (4_000_000, 4_000_000))         # the old job advanced the stamp, record kept
    assert (st / "last-nightly-sync.roots").read_text() == record
    r = _roots_night(env)
    assert r.returncode == 0 and "nothing_new" not in r.stdout and '"roots_imported": 2' in r.stdout, r.stdout + r.stderr
    assert ingest_log.read_text().split() == [str(brain / "vault"), str(brain / "topics")]
    ingest_log.unlink()
    r = _roots_night(env)                                                   # record rebound to the new stamp
    assert r.returncode == 0 and "nothing_new" in r.stdout, r.stdout + r.stderr


# ---- reviewer 6906e1951a27 (t_39181985): no loader reads a profile left in the pre-4.1 deploy/stack/hosts/ ---------
# Every name-to-profile resolution reads site/hosts/: gbrainctl.load_host (render/compose/build/up/status/swap and
# gbrain_standby.load, gbrain_swap.load_side), gbrain_standby.primary_revision, window_lib.load_host (gbrain-cutover,
# gbrain-rollback), window_lib.drill_check, gbrain-stack-watch. A --host-file loads only the path it is given.
# Measured on a copy of deploy/stack with an untracked profile in the old directory: every loader ignores it.
_STRAY_MODS = ("gbrainctl_lib", "gbrain_standby", "gbrain_swap", "window_lib")


def _load_copy(name, path):
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    spec = importlib.util.spec_from_loader(name, loader)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    loader.exec_module(mod)
    return mod


def test_no_loader_reads_a_profile_left_in_the_old_hosts_dir(tmp_path):
    copy = tmp_path / "stack"
    base_ignore = shutil.ignore_patterns("tests", "__pycache__", ".env", "secrets")

    def ignore(d, names):          # never read the checkout's own old hosts/ (reviewer 17de3b290c96): a scratch tree
        return set(base_ignore(d, names)) | ({"hosts"} if Path(d) == STACK else set())

    shutil.copytree(STACK, copy, ignore=ignore)
    assert not (copy / "hosts").exists()
    (copy / "hosts").mkdir()
    site_rev = tomllib.loads((copy / "site" / "hosts" / "studio.toml").read_text())["revision"]
    studio = tomllib.loads((copy / "site" / "hosts" / "studio.toml").read_text())
    stray = ('name = "stray"\ncompose_project = "gbrain"\nrevision = "0000000000000000000000000000000000000000"\n'
             'stack_dir = "/nonexistent"\npg_container = "stray-pg"\npg_volume = "stray-vol"\n[ports]\npg = 59999\n')
    (copy / "hosts" / "stray.toml").write_text(stray)
    # a stale copy of a site profile under its own name: name resolution must still read site/hosts/studio.toml
    (copy / "hosts" / "studio.toml").write_text(stray.replace('"stray"', '"studio"', 1))
    saved_mods = {k: sys.modules.get(k) for k in _STRAY_MODS}
    saved_path = list(sys.path)
    try:
        for k in _STRAY_MODS:
            sys.modules.pop(k, None)
        sys.path.insert(0, str(copy))
        ctl = _load_copy("gbrainctl_lib", copy / "gbrainctl")
        sb = _load_copy("gbrain_standby", copy / "gbrain_standby.py")
        sw = _load_copy("gbrain_swap", copy / "gbrain_swap.py")
        wl = _load_copy("window_lib", copy / "window_lib.py")
        watch = _load_copy("gbrain_stack_watch_copy", copy / "gbrain-stack-watch")
        # every module under test is the copy's (not the checkout's, which has no old hosts/ directory)
        assert sw.SB is sb and {Path(m.__file__).parent for m in (ctl, sb.G, sb, sw, wl, watch)} == {copy}
        # gbrainctl verbs (and gbrain_standby.load, which calls it)
        with pytest.raises(ctl.RenderError, match="not found"):
            ctl.load_host("stray", None)
        assert ctl.load_host("studio", None)["revision"] == site_rev
        with pytest.raises(sb.RenderError, match="not found"):
            sb.load("stray", None)
        # the standby doctor's primary pin
        assert sb.primary_revision({}, {"primary": "stray"}) is None
        assert sb.primary_revision({}, {"primary": "studio"}) == site_rev
        # gbrainctl swap
        with pytest.raises(sw.Refused, match="not found"):
            sw.load_side("stray", None)
        # gbrain-cutover / gbrain-rollback
        with pytest.raises(FileNotFoundError):
            wl.load_host("stray", None, str(tmp_path))
        assert wl.load_host("studio", None, str(tmp_path))["revision"] == site_rev
        # the drill collision check: the stray "production" profile's targets are not compared
        assert wl.drill_check({"pg_container": "stray-pg", "pg_volume": "stray-vol", "ports": {"pg": 59999}}) == \
            ("safe", [])
        assert wl.drill_check({"pg_container": studio["pg_container"]})[0] == "collision"
        # gbrain-stack-watch: refuses before any docker call
        with pytest.raises(FileNotFoundError):
            watch.main(["--host", "stray", "--no-github", "--check"])
    finally:
        sys.path[:] = saved_path
        for k, v in saved_mods.items():
            if v is None:
                sys.modules.pop(k, None)
            else:
                sys.modules[k] = v
        sys.modules.pop("gbrain_stack_watch_copy", None)


# ---- refactor 4.1 (t_f692ef58): the import roots are the site's, rendered comma-separated; no built-in default ----
# The list nightly-sync.sh carried as its default before 4.1; the site's value must be the same roots in the same order.
PRE_SITE_ROOTS = ("vault x-bookmarks personal entities topics media/by-channel media/collections media/non-video "
                  "media/by-creator media/books").split()


def _dry_night(tmp_path, roots):
    gb, st, lib = tmp_path / "gb", tmp_path / "state", tmp_path / "lib"
    for d in ("vault", "media/books"):
        (gb / "brain" / d).mkdir(parents=True)
    st.mkdir()
    lib.mkdir()
    shutil.copy(STACK / "cron" / "lib" / "import-exts.sh", lib)
    (lib / "audit_lock.py").write_text("import sys; sys.exit(0)\n")
    env = {k: v for k, v in os.environ.items() if k != "GBRAIN_IMPORT_ROOTS"}
    env.update({"GBRAIN_HOME": str(gb), "GBRAIN_STATE_DIR": str(st), "GBRAIN_CRON_LIB": str(lib)})
    if roots is not None:
        env["GBRAIN_IMPORT_ROOTS"] = roots
    r = subprocess.run(["bash", str(STACK / "cron" / "jobs" / "nightly-sync.sh"), "--dry-run"], env=env,
                       capture_output=True, text=True)
    return r, gb / "brain"


def test_site_import_roots_are_the_pre_site_default():
    site = tomllib.loads((STACK / "site" / "site.toml").read_text())
    assert site["nightly_roots"].split(",") == PRE_SITE_ROOTS


def test_nightly_imports_each_comma_separated_root_in_order(tmp_path):
    r, brain = _dry_night(tmp_path, "media/books,absent,vault")
    assert r.returncode == 0, r.stdout + r.stderr
    assert [l for l in r.stdout.splitlines() if l.startswith("DRY-RUN: would import")] == [
        f"DRY-RUN: would import {brain}/media/books", f"DRY-RUN: would import {brain}/vault"]


def test_nightly_without_import_roots_fails_and_imports_nothing(tmp_path):
    r, _ = _dry_night(tmp_path, None)
    assert r.returncode != 0 and "GBRAIN_IMPORT_ROOTS unset" in r.stderr, r.stdout + r.stderr
    assert "would import" not in r.stdout


@pytest.mark.parametrize("roots,says", [("", "GBRAIN_IMPORT_ROOTS unset"), (",", "names no import root"),
                                        (" , ,", "names no import root")])
def test_nightly_with_an_import_root_list_of_no_root_fails_by_name(tmp_path, roots, says):
    # compose passes an unset key through as "" (docker-compose.yaml has no `:?` for it), so "" must refuse too
    r, _ = _dry_night(tmp_path, roots)
    assert r.returncode != 0 and says in r.stderr, r.stdout + r.stderr
    assert "would import" not in r.stdout


def test_render_refuses_an_import_root_list_of_no_root():
    schema = tomllib.loads((STACK / "env.schema.toml").read_text())
    h = gbrainctl.load_host(None, str(STACK / "site" / "hosts" / "studio-proof.toml"))
    site, refs = gbrainctl.load_site()
    with pytest.raises(gbrainctl.RenderError, match="GBRAIN_IMPORT_ROOTS: the comma-separated list names no item"):
        gbrainctl.resolve(schema, h, None, {**site, "nightly_roots": ",,"}, refs)


def test_gate_and_import_share_one_extension_list():
    sync = (STACK / "cron" / "jobs" / "nightly-sync.sh").read_text()
    ingest = (STACK / "cron" / "lib" / "ingest-chunked.sh").read_text()
    assert '. "$LIB/import-exts.sh"' in sync and '/import-exts.sh"' in ingest
    for text in (sync, ingest):
        assert '"*.md"' not in text and '".mdx"' not in text and "'.mdx'" not in text


# ---- semgrep missing-user: every stack image ends on a non-root USER -----------------------------------------
@pytest.mark.parametrize("img", ["server", "rerank", "cron"])
def test_images_run_as_the_stack_uid(img):
    lines = [l.strip() for l in (STACK / img / "Dockerfile").read_text().splitlines()]
    users = [l.split(None, 1)[1] for l in lines if l.startswith("USER ")]
    assert users and users[-1] == "${GBRAIN_UID}:${GBRAIN_GID}"
    assert lines.index(next(l for l in lines if l.startswith("USER ${GBRAIN_UID}"))) < max(
        i for i, l in enumerate(lines) if l.startswith(("ENTRYPOINT", "CMD")))


# ---- refactor 4.1 round 4 (independent read t_919f2531): no image built from the repo root carries the site ------
def _root_context_dockerfiles() -> list[Path]:
    """Every tracked Dockerfile whose build context is the repo root: a COPY/ADD source (other than `.`) that exists
    from the repo root but not beside the Dockerfile."""
    root = STACK.parents[1]
    files = subprocess.run(["git", "-C", str(root), "ls-files"], capture_output=True, text=True, check=True).stdout
    found = []
    for rel in files.split():
        if Path(rel).name != "Dockerfile":
            continue
        df = root / rel
        srcs = []
        for line in df.read_text().splitlines():
            parts = line.split()
            if parts and parts[0] in ("COPY", "ADD"):
                srcs += [s for s in parts[1:-1] if not s.startswith("--") and s != "."]
        if any((root / s).exists() and not (df.parent / s).exists() for s in srcs):
            found.append(df)
    return found


def test_every_root_context_dockerfile_ignores_the_site():
    found = _root_context_dockerfiles()
    rels = sorted(str(p.relative_to(STACK.parents[1])) for p in found)
    assert {"deploy/stack/server/Dockerfile", "tests/docker/Dockerfile"} <= set(rels), rels
    for df in found:
        ignore = df.with_name(df.name + ".dockerignore")
        lines = ignore.read_text().splitlines() if ignore.exists() else []
        assert "deploy/stack/site" in [l.strip() for l in lines], f"{ignore} does not name deploy/stack/site"


# ---- Prism 79c5595441c1: a forwarded --project-name cannot retarget compose past the guard -------------------
@pytest.mark.parametrize("args", [["up", "--project-name=gbrain", "--dry-run"], ["up", "--project-name", "gbrain"],
                                  ["down", "-p", "gbrain"], ["down", "-pgbrain"], ["up", "-dp", "gbrain"]])
@pytest.mark.parametrize("allow", [False, True])
def test_compose_refuses_forwarded_project_override(prod_stack, capsys, args, allow):
    _, stack, log = prod_stack
    with pytest.raises(SystemExit) as e:
        gbrainctl.main(["compose", "--host-file", str(STACK / "site" / "hosts" / "studio-proof.toml"), "--stack-dir", str(stack)]
                       + (["--allow-prod"] if allow else []) + ["--"] + args)
    assert e.value.code == 64
    assert "refusing compose project override" in capsys.readouterr().err
    assert not log.exists()                                    # docker never ran


def test_updown_refuses_forwarded_project_override(prod_stack, capsys):
    _, stack, log = prod_stack
    with pytest.raises(SystemExit) as e:
        gbrainctl.main(["down", "--host-file", str(STACK / "site" / "hosts" / "studio-proof.toml"), "--stack-dir", str(stack),
                        "--", "--project-name=gbrain"])
    assert e.value.code == 64 and not log.exists()


# ---- Prism 7945fb55fb98: the rerank proxy never follows a redirect (the bearer would go with it) --------------
def test_rerank_proxy_refuses_redirects(monkeypatch):
    import http.server
    import threading
    seen = []

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_POST(self):
            seen.append((self.path, self.headers.get("Authorization")))
            self.send_response(302)
            self.send_header("Location", f"http://127.0.0.1:{self.server.server_port}/elsewhere")
            self.send_header("Content-Length", "0")
            self.end_headers()

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{srv.server_port}"
    monkeypatch.setenv("RERANK_PRIMARY_BASE", base)
    monkeypatch.setenv("DEEPINFRA_KEY_FILE", "/nonexistent")
    proxy = load("rerank_proxy", STACK / "rerank" / "proxy.py")
    try:
        with pytest.raises(urllib.error.HTTPError) as e:
            proxy._post(base + "/v1/rerank", {"q": 1}, {"Authorization": "Bearer t"}, 5)
        assert e.value.code == 302
        assert seen == [("/v1/rerank", "Bearer t")]              # the redirect target was never requested
    finally:
        srv.shutdown()


# ---- Prism d41bb2babef3: rows already in the DB do not complete a root whose import pass failed ---------------
def _ingest(tmp_path, rcs, max_passes):
    lib = tmp_path / "lib"
    lib.mkdir()
    for f in ("ingest-chunked.sh", "import-exts.sh"):
        shutil.copy(STACK / "cron" / "lib" / f, lib)
    root = tmp_path / "root"
    root.mkdir()
    (tmp_path / "rcs").write_text("\n".join(rcs) + "\n")
    fake = tmp_path / "fake-gbrain"
    fake.write_text(f'#!/bin/bash\nn=$(cat {tmp_path}/calls 2>/dev/null | wc -l); echo x >> {tmp_path}/calls\n'
                    f'exit "$(sed -n "$((n + 1))p" {tmp_path}/rcs)"\n')
    fake.chmod(0o755)
    h = lib / "harness.sh"
    h.write_text('INGEST_CHUNKED_SOURCE_ONLY=1 . "$(dirname "$0")/ingest-chunked.sh"\n'
                 'db_engine() { echo postgres; }\nreadback() { echo "1 1"; }\nmain "$1"\n')
    env = {**os.environ, "GBRAIN_DIR": str(tmp_path), "GBRAIN_CMD": str(fake), "INGEST_LOG": str(tmp_path / "log"),
           "WATCHDOG_POLL_S": "0.1", "PASS_GAP_S": "0", "MAX_PASSES": str(max_passes)}
    r = subprocess.run(["bash", str(h), str(root)], env=env, capture_output=True, text=True, timeout=60)
    return r.returncode, len((tmp_path / "calls").read_text().split()), (tmp_path / "log").read_text()


def test_ingest_failed_pass_with_full_readback_runs_another_pass(tmp_path):
    rc, calls, log = _ingest(tmp_path, ["1", "0"], 8)
    assert (rc, calls) == (0, 2), log
    assert "COMPLETE after pass 2" in log


def test_ingest_never_completes_on_readback_alone(tmp_path):
    rc, calls, log = _ingest(tmp_path, ["1", "1"], 2)
    assert (rc, calls) == (1, 2), log
    assert "COMPLETE" not in log


# ---- t_1f1ea912: a file refused for a slug over 255 failed the night on 2026-12-27 and 12-28 (8 passes each) ----------
# The importer's own lines from /state/ingest-chunk.log, 2026-12-28, with placeholder names.
_REFUSED = ["research/Ex16 Acme Example company news 2018: Chair (extract made by a-tool).md",
            "research/Ex68 Alice Example role records - A v B (extract made by a-tool).md"]


def _refusal(rel, n=260):
    return (f"  Skipped {rel}: The page slug is {n} characters; a slug can be at most 255, so the page was not written. "
            "Shorten the file's path (or its slug: line), then write the page again.")


def _summary(errors):
    return ["  Checkpoint preserved (%d errors). Run again to retry failed files." % errors, "Import complete (431.4s):",
            "  0 pages imported", f"  39188 pages skipped (39186 unchanged, {errors} errors, 0 malformed filenames)"]


def _refused_night(tmp_path, lines, readback="38928 38987 1", passes=8):
    """main() with a fake import that prints `lines` and exits 1 on every pass."""
    lib, root = tmp_path / "lib", tmp_path / "root"
    lib.mkdir()
    root.mkdir()
    for f in ("ingest-chunked.sh", "import-exts.sh"):
        shutil.copy(STACK / "cron" / "lib" / f, lib)
    (tmp_path / "lines").write_text("".join(x + "\n" for x in lines))
    fake = tmp_path / "fake-gbrain"
    fake.write_text(f'#!/bin/sh\necho x >> "{tmp_path}/calls"\ncat "{tmp_path}/lines"\nexit 1\n')
    fake.chmod(0o755)
    h = lib / "harness.sh"
    h.write_text('INGEST_CHUNKED_SOURCE_ONLY=1 . "$(dirname "$0")/ingest-chunked.sh"\n'
                 f'db_engine() {{ echo postgres; }}\nreadback() {{ echo "{readback}"; }}\nmain "$1"\n')
    env = {**os.environ, "GBRAIN_DIR": str(tmp_path), "GBRAIN_CMD": str(fake), "INGEST_LOG": str(tmp_path / "log"),
           "WATCHDOG_POLL_S": "0.1", "PASS_GAP_S": "0", "MAX_PASSES": str(passes)}
    r = subprocess.run(["bash", str(h), str(root)], env=env, capture_output=True, text=True, timeout=60)
    return r.returncode, len((tmp_path / "calls").read_text().split()), (tmp_path / "log").read_text()


@pytest.mark.parametrize("readback", ["38928 38987 1", "10 12 0"])   # the real night; a small root, over 0.5% missing
def test_ingest_files_refused_for_their_slug_complete_the_root_in_one_pass(tmp_path, readback):
    rc, calls, log = _refused_night(tmp_path, [_refusal(x) for x in _REFUSED] + _summary(2), readback)
    assert (rc, calls) == (0, 1), log
    assert [ln for ln in log.splitlines() if ln.startswith("REFUSED: ")] == [f"REFUSED: {x}" for x in _REFUSED]


@pytest.mark.parametrize("lines", [
    [_refusal(_REFUSED[0])] + _summary(2),                                       # one more error, of another kind
    ["  Skipped a.md: Invalid frontmatter"] + _summary(1),                       # another refusal
    [_refusal(_REFUSED[0])],                                                     # died before its summary
    _summary(0)])                                                                # rc 1 with no file error
def test_ingest_any_other_failure_still_fails_the_root(tmp_path, lines):
    rc, calls, log = _refused_night(tmp_path, lines, passes=2)
    assert (rc, calls) == (1, 2), log
    assert "REFUSED: " not in log and "COMPLETE" not in log


def test_ingest_refusals_over_the_missing_limit_do_not_hide_other_missing_files(tmp_path):
    rc, _, log = _refused_night(tmp_path, [_refusal(x) for x in _REFUSED] + _summary(2), "10 13 0", passes=1)
    assert rc == 1 and "COMPLETE" not in log, log


def test_the_refusal_text_is_the_importers():
    src = STACK.parents[1] / "src"
    assert "characters; a slug can be at most 255, so the page was not written." in (src / "core/markdown.ts").read_text()
    imp = (src / "commands/import.ts").read_text()
    assert "`  Skipped ${relativePath}: ${result.error}`" in imp
    assert "pages skipped (${skipped - failures.length - malformedFileSkips} unchanged, ${errors} errors, " in imp


def test_nightly_names_refused_files_of_every_root_in_the_receipt(tmp_path):
    env, _, st, _ = _roots_night_env(tmp_path, "vault,topics")
    (tmp_path / "lib" / "ingest-chunked.sh").write_text(
        'case "$1" in */vault) echo "REFUSED: a \\"b\\" é.md" > "$INGEST_LOG" ;; *) echo ok > "$INGEST_LOG" ;; esac\n')
    r = _roots_night(env)
    assert r.returncode == 0, r.stdout + r.stderr
    eff = json.loads(r.stdout.splitlines()[-1].removeprefix("EFFECT "))
    assert (eff["files_refused"], eff["files_refused_names"]) == (1, ['vault/a "b" é.md']), eff
    r = _roots_night(env)       # nothing newer, but no fast path: a rename (mv keeps the mtime) must be seen
    assert '"roots_imported": 2' in r.stdout and '"files_refused": 1' in r.stdout, r.stdout
    (tmp_path / "lib" / "ingest-chunked.sh").write_text('echo ok > "$INGEST_LOG"\n')
    r = _roots_night(env)                                                      # renamed: imported, none refused
    assert '"roots_imported": 2' in r.stdout and "files_refused" not in r.stdout, r.stdout
    assert "nothing_new" in _roots_night(env).stdout                           # and the fast path is back


# ---- t_4b334a10: a file the importer drops as a slug collision is SKIPPED by name, not missing ---------------
# Reproduced 2026-12-18: media-brain-bridge minted a second spelling of 136 books (`Wild Ivy Spiritual ...` next
# to July's `Wild Ivy  Spiritual ...`); both slugify to one page, the import kept the old file and logged
# "[import] slug collision", and the readback counted the new file missing (2441 of 2577), failing the night.
_KEPT = "Wild Ivy  Spiritual Autobiography of Zen M - Hakuin.md"
_LOST = "Wild Ivy Spiritual Autobiography of Zen M - Hakuin.md"
_KEPT_AND = "The Genial Idiot  His Views and Reviews - John Kendrick Bangs.md"
_LOST_AND = "The Genial Idiot His Views and Reviews - John Kendrick Bangs.md"


def _collision_line(lost, kept, slug="s"):
    return (f"[import] slug collision: {lost} and {kept} both map to {slug} in source default; "
            f"keeping {kept}. Rename one file to import both.")


def _readback_night(tmp_path, files, db_rows, import_stderr):
    """main() against a real root of `files`, a fake import that prints `import_stderr` and exits 0, and a
    fake psql (GBRAIN_PSQL_DIRECT=1) whose claims are `db_rows`: the real readback and expected_list run."""
    lib, gb, bindir, root = tmp_path / "lib", tmp_path / "gb", tmp_path / "bin", tmp_path / "books"
    for d in (lib, gb / ".gbrain", bindir, root):
        d.mkdir(parents=True)
    for f in ("ingest-chunked.sh", "import-exts.sh"):
        shutil.copy(STACK / "cron" / "lib" / f, lib)
    (gb / ".gbrain" / "config.json").write_text('{"engine": "postgres"}')
    for f in files:
        (root / f).write_text("---\ntype: book\n---\nbody\n")
    (tmp_path / "stderr").write_text("".join(line + "\n" for line in import_stderr))
    fake = bindir / "fake-gbrain"
    fake.write_text(f'#!/bin/sh\ncat "{tmp_path}/stderr" >&2\nexit 0\n')
    (tmp_path / "claims").write_text("".join(f"{r.lower()}\t\\N\n" for r in db_rows) + "END\n")
    psql = bindir / "psql"
    psql.write_text(f'#!/bin/sh\ncat >/dev/null\ncat "{tmp_path}/claims"\n')
    for x in (fake, psql):
        x.chmod(0o755)
    env = {**os.environ, "PATH": f"{bindir}:{os.environ['PATH']}", "GBRAIN_DIR": str(gb), "GBRAIN_CMD": str(fake),
           "INGEST_LOG": str(tmp_path / "log"), "GBRAIN_PSQL_DIRECT": "1", "WATCHDOG_POLL_S": "0.1",
           "PASS_GAP_S": "0", "MAX_PASSES": "1"}
    r = subprocess.run(["bash", str(lib / "ingest-chunked.sh"), str(root)], env=env, capture_output=True, text=True,
                       timeout=60)
    return r.returncode, (tmp_path / "log").read_text(), r.stderr


def test_ingest_slug_collision_loser_is_skipped_by_name_not_missing(tmp_path):
    rc, log, err = _readback_night(tmp_path, [_KEPT, _LOST, _KEPT_AND, _LOST_AND], [_KEPT, _KEPT_AND],
                                   [_collision_line(_LOST, _KEPT), _collision_line(_LOST_AND, _KEPT_AND)])
    assert rc == 0, log + err
    assert "READBACK: 2/4 importable files present in pages (missing 0, skipped 2 as slug collisions)" in log
    assert f"READBACK: skipped (slug collision, the import kept {_KEPT}): {_LOST}" in log
    assert f"READBACK: skipped (slug collision, the import kept {_KEPT_AND}): {_LOST_AND}" in log  # " and " in a name
    assert "COMPLETE after pass 1" in log


def test_ingest_unlogged_absent_file_is_still_missing(tmp_path):
    # the pre-fix night: the same DB state with no collision line names the loser, so it is missing
    rc, log, err = _readback_night(tmp_path, [_KEPT, _LOST], [_KEPT], [])
    assert rc == 1, log
    assert "missing 1, skipped 0 as slug collisions" in log
    assert "holds only 1 of 2 importable files" in err


def test_ingest_collision_whose_kept_file_is_absent_counts_missing(tmp_path):
    # the importer named a keeper, but no live row holds it: nothing of the pair is in the DB, both are missing
    rc, log, err = _readback_night(tmp_path, [_KEPT, _LOST, "other.md"], ["other.md"],
                                   [_collision_line(_LOST, _KEPT)])
    assert rc == 1, log
    assert "READBACK: 1/3 importable files present in pages (missing 2, skipped 0 as slug collisions)" in log


# ---- Prism 5c4347a17373: a git failure fails the night and leaves the stamp where it was -----------------------
_EMBED_OK = {"step": {"name": "embed", "scope": "global", "status": "ok"}, "embed": {"spent_today_usd": 0.12, "cap_usd": 1},
             "left_usd": 0.88, "stale_chunks": 0}
_EMBED_EFFECT = {"embed": "ok", "embed_reason": "", "embed_spent_today_usd": 0.12, "embed_cap_usd": 1, "embed_left_usd": 0.88,
                 "embed_stale_chunks": 0}


def _night(tmp_path, lock_index, extract_rc=0, roots="vault"):
    gb, st, lib, bindir = tmp_path / "gb", tmp_path / "state", tmp_path / "lib", tmp_path / "bin"
    for d in (gb / "brain" / "vault", st, lib, bindir):
        d.mkdir(parents=True)
    shutil.copy(STACK / "cron" / "lib" / "import-exts.sh", lib)
    (lib / "audit_lock.py").write_text("import sys; sys.exit(0)\n")
    (lib / "ingest-chunked.sh").write_text("exit 0\n")
    brain = gb / "brain"
    subprocess.run(["git", "init", "-q", str(brain)], check=True)
    (brain / "vault" / "a.md").write_text("new")
    if lock_index:
        (brain / ".git" / "index.lock").write_text("")
    stamp = st / "last-nightly-sync"
    stamp.write_text("")
    os.utime(stamp, (1_000_000, 1_000_000))
    # a stand-in gbrain CLI: records its argv and time budget, exits extract_rc
    gbrain = bindir / "gbrain"
    # `maintain --embed-only` answers like a night under the daily cap (t_d5143888)
    gbrain.write_text(f'#!/bin/sh\necho "$* budget_ms=$GBRAIN_EXTRACT_TIME_BUDGET_MS" >> "{bindir}/calls"\n'
                      f'case "$1" in maintain) echo \'{json.dumps(_EMBED_OK)}\'; exit 0 ;; esac\nexit {extract_rc}\n')
    gbrain.chmod(0o755)
    env = {**os.environ, "GBRAIN_HOME": str(gb), "GBRAIN_STATE_DIR": str(st), "GBRAIN_CRON_LIB": str(lib),
           "GBRAIN_IMPORT_ROOTS": roots, "GBRAIN_BIN": str(gbrain)}
    r = subprocess.run(["bash", str(STACK / "cron" / "jobs" / "nightly-sync.sh")], env=env, capture_output=True,
                       text=True)
    return r, stamp.stat().st_mtime


def test_nightly_git_failure_fails_and_keeps_stamp(tmp_path):
    r, mtime = _night(tmp_path, lock_index=True)
    assert r.returncode == 1 and "git add" in r.stdout, r.stdout + r.stderr
    assert mtime == 1_000_000


def test_nightly_commit_advances_stamp(tmp_path):
    r, mtime = _night(tmp_path, lock_index=False)
    assert r.returncode == 0 and '"brain_committed": 1' in r.stdout, r.stdout + r.stderr
    assert mtime > 1_000_000


# ---- t_85d4af12: the link step is `gbrain extract --stale` (gbrain has no extract-links verb at v0.48 or v0.60) ----
def _effect(stdout):
    line = [l for l in stdout.splitlines() if l.startswith("EFFECT ")][-1]
    return json.loads(line[len("EFFECT "):])


def test_nightly_runs_extract_stale_within_the_job_timeout(tmp_path):
    r, _ = _night(tmp_path, lock_index=False)
    assert r.returncode == 0, r.stdout + r.stderr
    assert _effect(r.stdout) == {"roots_imported": 1, "brain_committed": 1, **_EMBED_EFFECT, "extract": "ok", "extract_rc": 0,
                                 "roots_missing": []}
    assert (tmp_path / "bin" / "calls").read_text().splitlines() == ["maintain --embed-only --json budget_ms=",
                                                                     "extract --stale budget_ms=1800000"]
    code = [l for l in (STACK / "cron" / "jobs" / "nightly-sync.sh").read_text().splitlines() if not l.lstrip().startswith("#")]
    assert not [l for l in code if "extract-links" in l]


def test_nightly_extract_failure_shows_in_effect_and_keeps_the_import(tmp_path):
    r, mtime = _night(tmp_path, lock_index=False, extract_rc=3)
    assert r.returncode == 0, r.stdout + r.stderr
    assert _effect(r.stdout) == {"roots_imported": 1, "brain_committed": 1, **_EMBED_EFFECT, "extract": "fail", "extract_rc": 3,
                                 "roots_missing": []}
    assert mtime > 1_000_000
    assert "extract --stale rc=3" in (tmp_path / "state" / "nightly-sync.log").read_text()


# ---- refactor 4.1 round 4 (independent read t_919f2531): a night that finds no import root is a failure ----------
@pytest.mark.parametrize("roots,rc,imported,missing", [
    ("vaultt,nope", 1, 0, ["vaultt", "nope"]),          # zero found: fail (was "nothing new", rc 0), stamp kept
    ("vault,nope", 0, 1, ["nope"]),                     # some: imports what exists, names the missing one
    ("vault", 0, 1, []),                                # all
])
def test_nightly_names_missing_roots_and_fails_when_none_is_found(tmp_path, roots, rc, imported, missing):
    r, mtime = _night(tmp_path, lock_index=False, roots=roots)
    assert r.returncode == rc, r.stdout + r.stderr
    eff = _effect(r.stdout)
    assert (eff["roots_imported"], eff["roots_missing"]) == (imported, missing), r.stdout
    assert (mtime > 1_000_000) == (rc == 0)
    if rc:
        assert "none of the import roots" in r.stdout and not (tmp_path / "bin" / "calls").exists()


# ---- t_d3252f19 fix 1: a .env rendered for another host is refused (compose/up/down/status, and render over it) --
OTHER_HEADER = "# RENDERED by gbrainctl abc schema=def from hosts/studio.toml; do not edit\n"


@pytest.mark.parametrize("argv", [["compose", "--", "ps"], ["compose", "--", "up"], ["down"], ["status"]])
def test_compose_verbs_refuse_env_rendered_for_another_host(prod_stack, capsys, argv):
    _, stack, log = prod_stack
    (stack / ".env").write_text(OTHER_HEADER)                  # the prod stack dir; the host below is studio-proof
    with pytest.raises(SystemExit) as e:
        gbrainctl.main([argv[0], "--host-file", str(STACK / "site" / "hosts" / "studio-proof.toml"), "--stack-dir", str(stack)]
                       + argv[1:])
    assert e.value.code == 3
    assert "was rendered for host 'studio'" in capsys.readouterr().err
    assert not log.exists()                                    # docker never ran


def test_render_refuses_to_overwrite_another_hosts_env(tmp_path, fake_op, capsys):
    stack = tmp_path / "prod"
    stack.mkdir()
    (stack / ".env").write_text(OTHER_HEADER + "GBRAIN_PG_CONTAINER=gbrain-pg\n")
    (stack / "secrets").mkdir()
    (stack / "secrets" / "openai-door-key").write_text("PROD")
    with pytest.raises(SystemExit) as e:
        render("studio-proof", stack, capsys)
    assert e.value.code == 2
    assert "was rendered for host 'studio'" in capsys.readouterr().err
    assert (stack / ".env").read_text() == OTHER_HEADER + "GBRAIN_PG_CONTAINER=gbrain-pg\n"
    assert (stack / "secrets" / "openai-door-key").read_text() == "PROD"
    rc, out = render("studio-proof", tmp_path / "proof", capsys)   # its own (or an empty) stack dir still renders
    assert rc == 0 and "RENDER=ok host=studio-proof" in out.out
    rc, out = render("studio-proof", tmp_path / "proof", capsys)
    assert rc == 0 and "changed=0" in out.out


# ---- t_d3252f19 fixes 2 + 3: the runbook's restart-policy step and the rollback readbacks ------------------------
def _readme_section(title: str) -> str:
    text = (STACK / "README.md").read_text()
    return text.split(f"## {title}", 1)[1].split("\n## ", 1)[0]


def test_cutover_sets_old_pg_restart_policy_to_no_before_the_stop():
    cut = _readme_section("Cutover")
    upd = cut.index("docker update --restart=no gbrain-pg")
    readback = cut.index("docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' gbrain-pg", upd)
    assert upd < readback < cut.index("docker stop -t 60 gbrain-pg")
    rb = _readme_section("Rollback")
    assert "docker update --restart=unless-stopped gbrain-pg" in rb
    assert rb.index("--restart=unless-stopped") < rb.index("RestartPolicy.Name")


def test_rollback_pauses_the_watch_first_and_reads_back_every_step():
    rb = _readme_section("Rollback")
    pause = rb.index("hermes cron pause <gbrain-stack-watch row>")
    assert pause < rb.index("gbrainctl down")
    for readback in ("label=com.docker.compose.project=gbrain", "pg_isready", "127.0.0.1 5433",
                     "launchctl print gui/$U/$l", "http://127.0.0.1:8199/health", "http://127.0.0.1:18085/health"):
        assert readback in rb, readback
    resume = rb.index("hermes cron resume 9b1a4fdaaa2a")
    last = rb[resume:]
    assert "hermes cron list" in last and all(i in last.split("hermes cron list", 1)[1]
                                               for i in ("9b1a4fdaaa2a", "a3bcde3fa92e", "7d0b9686f64e"))


# ---- t_d3252f19 fix 4: the watch pages fallback use, DeepInfra 401/402 and a dead tunnel, once per episode -------
def _req(via: str) -> str:
    return f"[rerank-proxy] req 10:00:00 caller=? ua=- docs=5 top_n=3 q_len=4 q_sent=4 q=abcd1234 via={via} code=200 ms=9\n"


@pytest.fixture()
def watch(tmp_path, monkeypatch):
    """gbrain-stack-watch with a host file in tmp, a fake docker (sh) and fake /health (get_json)."""
    mod = load("gbrain_stack_watch", STACK / "gbrain-stack-watch")
    (tmp_path / "site" / "hosts").mkdir(parents=True)
    rd = tmp_path / "receipts"
    (tmp_path / "site" / "hosts" / "t.toml").write_text(
        f'compose_project = "gbrain"\nrevision = "{"a" * 40}"\ngbrain_home = "{tmp_path}"\n'
        f'receipts_dir = "{rd}"\nrerank_tunnel = true\nports = {{ serve = 1, rerank = 2 }}\n')
    monkeypatch.setattr(mod, "HERE", tmp_path)
    st = {"down": set(), "log": "", "health": {"status": "ok", "primary_ok": True, "fallback_armed": True}}

    def sh(*cmd, timeout=30, merge=False):
        if cmd[:2] == ("docker", "ps") and "-q" in cmd:
            svc = cmd[-1].rsplit("=", 1)[1]
            return 0, "" if svc in st["down"] else f"cid-{svc}"
        if cmd[:2] == ("docker", "inspect"):
            return 0, "a" * 40 + "|[]"
        if cmd[:2] == ("docker", "logs"):
            return 0, st["log"]
        return 0, ""

    def get_json(url, timeout=8):
        return {"engine": "postgres", "status": "ok"} if url.endswith(":1/health") else st["health"]

    monkeypatch.setattr(mod, "sh", sh)
    monkeypatch.setattr(mod, "get_json", get_json)
    return mod, st, rd


def _run_watch(mod, capsys):
    rc = mod.main(["--host", "t", "--no-github"])
    return rc, capsys.readouterr().out


def test_watch_green_is_silent(watch, capsys):
    mod, st, _ = watch
    st["log"] = _req("primary") * 50 + _req("fallback")       # 1 of 51: below the threshold
    assert _run_watch(mod, capsys) == (0, "")


def test_watch_checks_the_tunnel_when_the_profile_is_on(watch, capsys):
    mod, st, _ = watch
    st["down"].add("rerank-tunnel")
    rc, out = _run_watch(mod, capsys)
    assert rc == 1 and "service rerank-tunnel NOT RUNNING" in out


@pytest.mark.parametrize("log,expect", [
    (_req("primary") * 10 + _req("fallback") * 3, "3 of 13 requests"),
    (_req("none") + "[rerank-proxy] fallback ALSO failed: HTTP 402\n", "HTTP 402: OUT OF FUNDS"),
    ("[rerank-proxy] fallback ALSO failed: HTTP 401\n", "HTTP 401: rejected the key"),
])
def test_watch_pages_fallback_use_and_deepinfra_auth(watch, capsys, log, expect):
    mod, st, _ = watch
    st["log"] = log
    rc, out = _run_watch(mod, capsys)
    assert rc == 1 and expect in out, out


def test_watch_pages_unarmed_fallback(watch, capsys):
    mod, st, _ = watch
    st["health"] = {"status": "ok", "primary_ok": True, "fallback_armed": False}
    rc, out = _run_watch(mod, capsys)
    assert rc == 1 and "fallback NOT armed" in out


def test_watch_pages_each_failure_once(watch, capsys):
    mod, st, rd = watch
    rd.mkdir()
    (rd / "ARMED-AT").write_text("")
    for job in mod.PERIOD_GRACE_S:
        (rd / f"{job}.json").write_text(json.dumps({"result": "ok"}))
    fail = {"result": "fail", "rc": 1, "ended": "2026-11-21T03:30:00", "tail": ["boom"]}
    (rd / "pg-backup.json").write_text(json.dumps(fail))
    st["down"].add("rerank-tunnel")
    rc, out = _run_watch(mod, capsys)
    assert rc == 1 and "cron job pg-backup fail" in out and "rerank-tunnel NOT RUNNING" in out
    assert _run_watch(mod, capsys) == (0, "")                  # the same failures an hour later: no repeat
    (rd / "pg-backup.json").write_text(json.dumps({**fail, "ended": "2026-11-22T03:30:00"}))
    rc, out = _run_watch(mod, capsys)                          # a new failed run pages, the open tunnel does not
    assert rc == 1 and "2026-11-22T03:30:00" in out and "rerank-tunnel" not in out
    st["down"].clear()
    assert _run_watch(mod, capsys) == (0, "")                  # tunnel back: the episode closes
    st["down"].add("rerank-tunnel")
    rc, out = _run_watch(mod, capsys)                          # and a new episode pages again
    assert rc == 1 and "rerank-tunnel NOT RUNNING" in out


# ---- t_1f1ea912: --findings gives the caller every open fault by a key that lasts as long as the fault --------------
def _findings(mod, capsys):
    assert mod.main(["--host", "t", "--no-github", "--findings"]) == 0
    d = json.loads(capsys.readouterr().out)
    return dict(d["findings"]), d["held"]


def _sync_receipt(rd, result, ended, **kw):
    rd.mkdir(exist_ok=True)
    (rd / "ARMED-AT").touch()
    (rd / "nightly-sync.json").write_text(json.dumps({"result": result, "rc": int(result != "ok"), "ended": ended, **kw}))


def test_findings_keep_a_failed_import_open_under_one_key_until_it_is_ok(watch, capsys):
    mod, _, rd = watch
    for ended in ("2026-12-27T04:45:59-0800", "2026-12-27T04:45:59-0800", "2026-12-28T04:39:58-0800"):
        _sync_receipt(rd, "fail", ended, tail=["import personal rc=1"])
        got, held = _findings(mod, capsys)              # every run, not the first one only
        assert list(got) == ["cron-fail:nightly-sync"] and ended in got["cron-fail:nightly-sync"]
        assert held == ["files-refused:nightly-sync"]
    _sync_receipt(rd, "ok", "2026-12-29T03:50:00-0800")
    assert _findings(mod, capsys) == ({}, [])


def test_findings_hold_a_failed_import_while_the_stack_is_disarmed(watch, capsys):
    mod, _, rd = watch
    _sync_receipt(rd, "fail", "2026-12-28T04:39:58-0800")
    since = time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(time.time() - 60))
    os.utime(rd / "nightly-sync.json", (time.time() - 60, time.time() - 60))
    (rd / "nightly-sync.skipped.json").write_text(json.dumps({"since": since, "skipped": 1, "at": since}))
    assert _findings(mod, capsys) == ({}, ["cron-fail:nightly-sync", "files-refused:nightly-sync"])   # not read as recovered


def test_findings_hold_a_failed_import_over_a_night_skipped_on_the_audit_lock(watch, capsys):
    mod, _, rd = watch
    _sync_receipt(rd, "ok", "2026-12-29T03:30:05-0800", effect={"skipped_audit_lock": 1})    # imported nothing
    assert _findings(mod, capsys) == ({}, ["cron-fail:nightly-sync", "files-refused:nightly-sync"])


def test_watch_names_files_the_import_refused(watch, capsys):
    mod, _, rd = watch
    _sync_receipt(rd, "ok", "2026-12-29T03:50:00-0800", effect={"files_refused": 2, "files_refused_names": ["p/a.md", "p/b.md"]})
    got, _ = _findings(mod, capsys)
    assert list(got) == ["files-refused:nightly-sync"]
    assert "2 file(s)" in got["files-refused:nightly-sync"] and "p/a.md" in got["files-refused:nightly-sync"]


def test_watch_does_not_page_a_deferred_pg_backup(watch, capsys):
    """t_710a0b8f: the host re-runs it; a second missed night comes back as `fail` and pages."""
    mod, _, rd = watch
    rd.mkdir()
    (rd / "ARMED-AT").write_text("")
    for job in mod.PERIOD_GRACE_S:
        (rd / f"{job}.json").write_text(json.dumps({"result": "ok"}))
    (rd / "pg-backup.json").write_text(json.dumps({"result": "deferred", "rc": 76, "ended": "2026-12-22T04:15:09"}))
    assert _run_watch(mod, capsys) == (0, "")


def test_watch_check_reports_every_finding_and_keeps_no_state(watch, capsys):
    """--check (cutover C14, Prism 5fd839303bc5): the same finding twice is rc 1 twice, and no episode file."""
    mod, st, rd = watch
    st["down"].add("rerank-tunnel")
    for _ in range(2):
        assert mod.main(["--host", "t", "--no-github", "--check"]) == 1
        assert "rerank-tunnel NOT RUNNING" in capsys.readouterr().out
    assert not (rd / mod.STATE_FILE).exists()


def test_watch_state_write_does_not_follow_a_planted_symlink(watch, tmp_path):
    """Prism 110df17353ff: the receipts dir is container-writable, so a symlink planted at a predictable temp path
    must not be written through."""
    mod, _, rd = watch
    rd.mkdir()
    victim = tmp_path / "victim"
    victim.write_text("keep\n")
    state = rd / mod.STATE_FILE
    (rd / (mod.STATE_FILE + ".tmp")).symlink_to(victim)
    mod.page_new([("k", "t")], state)
    assert victim.read_text() == "keep\n"
    assert json.loads(state.read_text())["open"] == ["k"] and not state.is_symlink()
    assert sorted(p.name for p in rd.iterdir()) == sorted([mod.STATE_FILE, mod.STATE_FILE + ".tmp"])


# ---- t_710a0b8f: a dark NAS defers one night (rc 76, result=deferred); everything else still fails -----------------
@pytest.mark.parametrize("nas_up,age_h,result", [
    (False, 24, "deferred"),     # 12-22 04:15: the planned NAS window
    (False, 45, "fail"),         # the night before was missed too
    (False, None, "fail"),       # never a good dump
    (True, 24, "fail"),          # the NAS answers, the repo does not
])
def test_pg_backup_defers_one_night_while_the_nas_is_dark(tmp_path, nas_up, age_h, result):
    """The real job under the real gbrainjob, with a restic that cannot open the repo."""
    b, stamps, st = _fake_bin(tmp_path / "bin", {}), tmp_path / "stamps", tmp_path / "state"
    stamps.mkdir()
    (b / "restic").write_text("#!/bin/sh\nexit 1\n")
    (b / "restic").chmod(0o755)
    (tmp_path / "pw").write_text("pw")
    if age_h is not None:
        (stamps / "last-success-gbrain-pg-backup").write_text(f"{int(time.time()) - age_h * 3600} snapshot=0 processed=1\n")
    srv = socket.socket()
    srv.bind(("127.0.0.1", 0))
    if nas_up:
        srv.listen(4)            # bound but not listening = connection refused
    env = {**os.environ, "PATH": f"{b}:{os.environ['PATH']}", "GBRAIN_STATE_DIR": str(st), "GBRAIN_RESTIC_HOST": "h",
           "GBRAIN_RESTIC_REPO": "sftp:truenas_admin@127.0.0.1:/mnt/x", "GBRAIN_NAS_PORT": str(srv.getsockname()[1]),
           "RESTIC_PASSWORD_FILE": str(tmp_path / "pw"), "GBRAIN_BACKUP_STAMP_DIR": str(stamps),
           "GBRAIN_JOBS_DIR": str(STACK / "cron" / "jobs"), "GBRAIN_RECEIPTS_DIR": str(tmp_path / "receipts")}
    r = subprocess.run([sys.executable, str(STACK / "cron" / "gbrainjob"), "run", "pg-backup"], env=env,
                       capture_output=True, text=True, timeout=60)
    srv.close()
    rec = json.loads((tmp_path / "receipts" / "pg-backup.json").read_text())
    assert (r.returncode, rec["rc"], rec["result"]) == ((76, 76, "deferred") if result == "deferred" else (1, 1, "fail")), r
    assert ("deferred: NAS 127.0.0.1 does not answer (last dump 24 h old)" in r.stdout) == (result == "deferred"), r.stdout
    assert ("FAILED: restic repo unreadable" in r.stdout) == (result == "fail"), r.stdout


# ---- t_d3252f19 fix 5: pg-backup fails a dump below 80% of the last good run's processed bytes ------------------
FAKE_RESTIC = """#!/bin/sh
d=$(dirname "$0")
echo "$*" >> "$d/restic.log"
case "$*" in
  *backup*) printf '{"message_type":"summary","snapshot_id":"abcdef0123456789","total_bytes_processed":%s,"data_added":5}\\n' "$(cat "$d/proc")" ;;
esac
exit 0
"""


def _backup(tmp_path, proc: int, prev: int | None):
    bindir, stamps, st = tmp_path / "bin", tmp_path / "stamps", tmp_path / "state"
    for d in (bindir, stamps, st):
        d.mkdir(exist_ok=True)
    (bindir / "restic").write_text(FAKE_RESTIC)
    (bindir / "restic").chmod(0o755)
    (bindir / "proc").write_text(str(proc))
    (tmp_path / "pw").write_text("pw")
    stamp = stamps / "last-success-gbrain-pg-backup"
    if prev is not None:
        stamp.write_text(f"1700000000 snapshot=00000000 processed={prev} added=1\n")
    elif stamp.exists():
        stamp.unlink()
    env = {**os.environ, "PATH": f"{bindir}:{os.environ['PATH']}", "GBRAIN_STATE_DIR": str(st),
           "GBRAIN_RESTIC_REPO": "x", "GBRAIN_RESTIC_HOST": "h", "RESTIC_PASSWORD_FILE": str(tmp_path / "pw"),
           "GBRAIN_BACKUP_STAMP_DIR": str(stamps)}
    r = subprocess.run(["bash", str(STACK / "cron" / "jobs" / "pg-backup.sh")], env=env, capture_output=True,
                       text=True, timeout=60)
    return r, stamp.read_text() if stamp.exists() else None, (bindir / "restic.log").read_text()


@pytest.mark.parametrize("proc,prev,ok", [
    (7_900_000, 10_000_000, False),    # below 80% of the last good run
    (8_000_000, 10_000_000, True),     # exactly 80%
    (2_000_000, None, True),           # first run: the 1 MB floor only
    (900_000, None, False),            # first run below the floor
])
def test_pg_backup_size_check_against_last_good_run(tmp_path, proc, prev, ok):
    r, stamp, rlog = _backup(tmp_path, proc, prev)
    if ok:
        assert r.returncode == 0 and f"processed={proc} " in stamp, r.stdout + r.stderr
    else:
        assert r.returncode == 1 and "FAILED" in r.stdout, r.stdout + r.stderr
        assert stamp == (None if prev is None else f"1700000000 snapshot=00000000 processed={prev} added=1\n")
        assert "forget --retry-lock 15m abcdef0123456789" in rlog   # the short snapshot was dropped


# ---- t_42d153a5: the hourly ls-remote failed silently in the cron runner's cwd; a disarmed tick left no trace ----
GBS_URL = "https://github.com/ANG-Ventures/gbrain-source.git"


def test_watch_ls_remote_survives_a_poisoned_cwd(watch, capsys, tmp_path, monkeypatch):
    """The cron runner starts the watch in ~/.hermes/scripts, a release snapshot whose `.git` file reads
    `gitdir: /nonexistent/release`: `git ls-remote <url>` died there with rc 128 every hour. Same cwd here, the real
    git, the URL rewritten to a local repo."""
    mod, _, _ = watch
    src = tmp_path / "src"
    subprocess.run(["git", "init", "-q", "-b", "master", str(src)], check=True)
    subprocess.run(["git", "-C", str(src), "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q",
                    "--allow-empty", "-m", "x"], check=True)
    sha = subprocess.run(["git", "-C", str(src), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    for k, v in {"GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_COUNT": "1",
                 "GIT_CONFIG_KEY_0": f"url.{src}.insteadOf", "GIT_CONFIG_VALUE_0": GBS_URL}.items():
        monkeypatch.setenv(k, v)
    poisoned = tmp_path / "release" / "scripts"
    poisoned.mkdir(parents=True)
    (tmp_path / "release" / ".git").write_text("gitdir: /nonexistent/release\n")
    monkeypatch.chdir(poisoned)
    assert subprocess.run(["git", "ls-remote", GBS_URL], capture_output=True).returncode == 128   # the bare call
    real_sh, fake_sh = load("gsw_real", STACK / "gbrain-stack-watch").sh, mod.sh
    monkeypatch.setattr(mod, "sh", lambda *c, **kw: real_sh(*c, **kw) if c[:1] == ("git",) else fake_sh(*c, **kw))
    assert mod.main(["--host", "t"]) == 0                                # pin lag is a note (t_1ec96864), not a page
    got = capsys.readouterr()
    assert "ls-remote" not in got.out + got.err and f"!= gbrain-source master {sha[:12]}" in got.err, got


def test_watch_ls_remote_failure_carries_the_error_and_a_streak_pages_again(watch, capsys, monkeypatch):
    mod, _, rd = watch
    fake_sh = mod.sh
    st = {"rc": 128, "out": "fatal: not a git repository: /nonexistent/release"}
    monkeypatch.setattr(mod, "sh", lambda *c, **kw: (st["rc"], st["out"]) if c[:1] == ("git",) else fake_sh(*c, **kw))
    outs = []
    for _ in range(mod.LS_REMOTE_STUCK_RUNS + 1):
        rc = mod.main(["--host", "t"])
        outs.append((rc, capsys.readouterr().out))
    assert outs[0][0] == 1 and "FAILED (rc=128: fatal: not a git repository: /nonexistent/release)" in outs[0][1]
    assert all(o == (0, "") for o in outs[1:-2])                        # the open key stays quiet ...
    rc, out = outs[-2]                                                   # ... until the streak is long enough
    assert rc == 1 and f"failed {mod.LS_REMOTE_STUCK_RUNS} runs in a row" in out and "NOT being checked" in out
    assert outs[-1] == (0, "")                                           # and that pages once too
    assert json.loads((rd / mod.STATE_FILE).read_text())["ls_remote_fails"] == mod.LS_REMOTE_STUCK_RUNS + 1
    st.update(rc=0, out="a" * 40 + "\trefs/heads/master")                # back: counter and episode close
    assert mod.main(["--host", "t"]) == 0
    assert "ls_remote_fails" not in json.loads((rd / mod.STATE_FILE).read_text())


def test_watch_pin_lag_is_a_note_once_per_pin_never_a_page(watch, capsys, monkeypatch, tmp_path):
    """t_1ec96864: the stack healthy on its pin paged (exit 1, 28 sends) each time gbrain-source master moved past the
    pin. Pin lag alone is a note: stderr + the notes log, once per pin, exit 0. The stack off its pin still pages."""
    mod, _, rd = watch
    fake_sh = mod.sh
    st = {"master": "b" * 40}
    monkeypatch.setattr(mod, "sh", lambda *c, **kw: (0, f"{st['master']}\trefs/heads/master")
                        if c[:1] == ("git",) else fake_sh(*c, **kw))
    monkeypatch.setattr(mod, "host_tooling_only", lambda pin, master, repo=None: False)
    rc, got = mod.main(["--host", "t"]), capsys.readouterr()
    assert rc == 0 and got.out == "" and f"pin {'a' * 12} != gbrain-source master {'b' * 12}" in got.err, got
    assert f"pin {'a' * 12} != gbrain-source master" in (rd / mod.NOTES_FILE).read_text()
    for m in ("c" * 40, "d" * 40):                                       # master moves, the same pin lags: quiet
        st["master"] = m
        got = capsys.readouterr() if mod.main(["--host", "t"]) == 0 else None
        assert got is not None and (got.out, got.err) == ("", ""), got
    assert (rd / mod.NOTES_FILE).read_text().count("!= gbrain-source master") == 1
    assert mod.main(["--host", "t", "--check"]) == 0                     # --check: a note is no finding
    assert f"master {'d' * 12}" in capsys.readouterr().err
    st["master"] = "a" * 40                                              # pin == master: the note episode closes
    assert mod.main(["--host", "t"]) == 0
    st["master"] = "e" * 40                                              # lagging again: a new note, still no page
    rc, got = mod.main(["--host", "t"]), capsys.readouterr()
    assert rc == 0 and got.out == "" and "master eeeeeeeeeeee" in got.err
    # the stack OFF its pin (a container on another revision) still pages
    monkeypatch.setattr(mod, "sh", lambda *c, **kw: (0, f"{st['master']}\trefs/heads/master") if c[:1] == ("git",)
                        else (0, "f" * 40 + "|[]") if c[:2] == ("docker", "inspect") else fake_sh(*c, **kw))
    rc, out = mod.main(["--host", "t"]), capsys.readouterr().out
    assert rc == 1 and f"runs revision {'f' * 40} != pinned {'a' * 12}" in out, out


def test_tick_while_disarmed_logs_and_writes_a_skip_receipt(tmp_path, monkeypatch, capsys):
    st, rcpt = tmp_path / "state", tmp_path / "receipts"
    monkeypatch.setattr(gbrainjob, "STATE", st)
    monkeypatch.setenv("GBRAIN_RECEIPTS_DIR", str(rcpt))
    assert gbrainjob.tick("deploy-parity") == 0
    assert gbrainjob.tick("deploy-parity") == 0
    out = capsys.readouterr().out
    assert out.count("GBRAINJOB job=deploy-parity result=skipped reason=disarmed") == 2 and "skipped=2" in out
    for d in (st / "results", rcpt):
        r = json.loads((d / "deploy-parity.skipped.json").read_text())
        assert r["job"] == "deploy-parity" and r["skipped"] == 2 and r["since"] <= r["at"]
        assert not (d / "deploy-parity.json").exists()                   # the last real result is untouched
    monkeypatch.setattr(gbrainjob.DbLock, "acquire", lambda self, timeout=30.0: None)
    (st / "ARMED").write_text("")
    gbrainjob.tick("deploy-parity")                                      # armed: a real result ends the streak
    assert json.loads((rcpt / "deploy-parity.json").read_text())["result"] == "fail"
    assert not (rcpt / "deploy-parity.skipped.json").exists() and not (st / "results" / "deploy-parity.skipped.json").exists()


def _skip_receipt(rd: Path, job: str, since_s_ago: float):
    since = time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(time.time() - since_s_ago))
    (rd / f"{job}.skipped.json").write_text(json.dumps({"job": job, "since": since, "at": since, "skipped": 3}))
    return since


def test_watch_pages_disarmed_since_in_place_of_stale(watch, capsys):
    mod, _, rd = watch
    rd.mkdir()
    (rd / "ARMED-AT").write_text("")
    old = time.time() - 40 * 3600
    for job in mod.PERIOD_GRACE_S:
        (rd / f"{job}.json").write_text(json.dumps({"result": "ok"}))
        os.utime(rd / f"{job}.json", (old, old))
    os.utime(rd / "ARMED-AT", (old, old))
    _skip_receipt(rd, "pg-backup", 3600)                                 # inside a planned window: quiet
    _skip_receipt(rd, "nightly-sync", 3600)
    _skip_receipt(rd, "upkeep", 3600)
    since = _skip_receipt(rd, "deploy-parity", mod.DISARMED_BOUND_S + 600)
    rc, out = _run_watch(mod, capsys)
    assert rc == 1 and f"cron job deploy-parity: stack DISARMED since {since}" in out, out
    assert "older than" not in out and "pg-backup" not in out and "nightly-sync" not in out
    assert _run_watch(mod, capsys) == (0, "")                            # once per episode
    _skip_receipt(rd, "pg-backup", mod.DISARMED_BOUND_S + 600)
    os.utime(rd / "pg-backup.skipped.json", (old, old))                  # a later real result could not delete it:
    (rd / "pg-backup.json").write_text(json.dumps({"result": "ok"}))     # the receipt is stale and ignored
    assert _run_watch(mod, capsys) == (0, "")


# ---- t_bc604322: a skip receipt outlives the re-arm until the daily job next runs; DISARMED only while disarmed NOW --
def _armed_probe(mod, monkeypatch, answer):
    """Fake the cron container's /state/ARMED probe: answer is the `docker exec` stdout ("missing" or an mtime)."""
    calls, fake_sh = [], mod.sh

    def sh(*cmd, **kw):
        if cmd[:2] == ("docker", "exec"):
            calls.append(cmd)
            return 0, answer()
        return fake_sh(*cmd, **kw)
    monkeypatch.setattr(mod, "sh", sh)
    return calls


def _window_after(rd: Path, mod):
    """The 2026-12-03 shape: every job last ran ok 40 h ago, deploy-parity's slot was skipped in a window that began
    past the bound, the other two jobs ran since."""
    rd.mkdir()
    (rd / "ARMED-AT").write_text("")
    old = time.time() - 40 * 3600
    os.utime(rd / "ARMED-AT", (old, old))
    for job in mod.PERIOD_GRACE_S:
        (rd / f"{job}.json").write_text(json.dumps({"result": "ok"}))
    (rd / "upkeep.closed-at").write_text(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()) + "\n")   # upkeep clean
    os.utime(rd / "deploy-parity.json", (old, old))
    return _skip_receipt(rd, "deploy-parity", 23 * 3600)


def test_watch_disarmed_now_past_the_bound_pages_disarmed(watch, capsys, monkeypatch):
    mod, _, rd = watch
    since = _window_after(rd, mod)
    calls = _armed_probe(mod, monkeypatch, lambda: "missing")
    rc, out = _run_watch(mod, capsys)
    assert calls and calls[0][2] == "cid-cron" and "/state/ARMED" in calls[0][-1]
    assert rc == 1 and f"cron job deploy-parity: stack DISARMED since {since}" in out, out
    assert "missed its slot" not in out


def test_watch_rearmed_with_a_stale_receipt_does_not_page_and_notes_the_missed_slot_once(watch, capsys, monkeypatch):
    mod, _, rd = watch
    since = _window_after(rd, mod)
    rearmed = int(time.time() - 3600)
    _armed_probe(mod, monkeypatch, lambda: str(rearmed))
    window = f"window {since} to {time.strftime('%Y-%m-%dT%H:%M:%S%z', time.localtime(rearmed))}"
    assert mod.main(["--host", "t", "--no-github"]) == 0
    first = capsys.readouterr()
    assert first.out == "", first.out                           # no DISARMED page, no 40 h stale page
    assert first.err.count("missed its slot") == 1 and "DISARMED" not in first.err, first.err
    assert f"cron job deploy-parity: missed its slot while disarmed ({window})" in first.err
    assert mod.main(["--host", "t", "--no-github"]) == 0
    assert capsys.readouterr() == ("", "")                      # the note appears once per episode
    # the scheduler drops stderr on exit 0, so the note's durable copy is the notes log, also written once
    log = (rd / mod.NOTES_FILE).read_text().splitlines()
    assert len(log) == 1 and f"missed its slot while disarmed ({window})" in log[0], log


def test_watch_rearmed_past_period_with_no_result_pages_overdue_once(watch, capsys, monkeypatch):
    mod, _, rd = watch
    _window_after(rd, mod)
    since = _skip_receipt(rd, "deploy-parity", mod.PERIOD_GRACE_S["deploy-parity"] + 3600)   # last skip before re-arm
    _armed_probe(mod, monkeypatch, lambda: str(int(time.time() - mod.PERIOD_GRACE_S["deploy-parity"] - 60)))
    rc, out = _run_watch(mod, capsys)
    assert rc == 1 and "cron job deploy-parity: no result since the stack was re-armed" in out and since in out, out
    assert "DISARMED" not in out
    assert _run_watch(mod, capsys) == (0, "")


def test_watch_marker_moved_back_with_an_old_mtime_dates_the_rearm_from_the_last_skip(watch, capsys, monkeypatch):
    """A marker moved aside and back keeps its old mtime; the job cannot have been re-armed before its last skipped
    tick, so the re-arm is the later of the two: a note, not an overdue page."""
    mod, _, rd = watch
    since = _window_after(rd, mod)
    r = json.loads((rd / "deploy-parity.skipped.json").read_text())
    last = time.time() - 60
    r["at"] = time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(last))
    (rd / "deploy-parity.skipped.json").write_text(json.dumps(r))
    _armed_probe(mod, monkeypatch, lambda: str(int(time.time() - 30 * 24 * 3600)))   # mtime far older than the receipt
    assert mod.main(["--host", "t", "--no-github"]) == 0
    got = capsys.readouterr()
    assert got.out == "", got.out                               # no overdue page, no DISARMED page
    assert f"missed its slot while disarmed (window {since} to {r['at']})" in got.err, got.err


def test_watch_unknown_arm_state_falls_back_to_the_receipt(watch, capsys, monkeypatch):
    mod, _, rd = watch
    since = _window_after(rd, mod)
    _armed_probe(mod, monkeypatch, lambda: "")                  # exec answered nothing usable
    rc, out = _run_watch(mod, capsys)
    assert rc == 1 and f"stack DISARMED since {since}" in out, out


# ---- refactor 4.1 round 1 (operator 12-06 18:59): only render (and up, which renders) reads site.toml/secrets.toml;
# the break-glass path (gbrain-rollback, gbrainctl compose/down with --host-file) works in a checkout with NO site/ ----
def test_break_glass_runs_in_a_checkout_without_site(tmp_path, fake_op, capsys):
    run = tmp_path / "run"
    shutil.copytree(STACK, run, ignore=shutil.ignore_patterns("tests", "__pycache__"))
    render("studio-proof", run, capsys)                       # a .env rendered while the site still existed
    co = tmp_path / "co"
    shutil.copytree(STACK, co, symlinks=True, ignore=shutil.ignore_patterns("tests", "__pycache__", "site", "hosts"))
    assert not (co / "site").exists() and not (co / "hosts").exists()
    hf = tmp_path / "h.toml"
    shutil.copy(STACK / "site" / "hosts" / "studio-proof.toml", hf)
    prod = tmp_path / "prod.toml"                              # the production profile, outside any site/
    shutil.copy(STACK / "site" / "hosts" / "studio.toml", prod)
    r = subprocess.run([sys.executable, str(co / "gbrain-rollback"), "--host-file", str(prod), "--stack-dir",
                        str(tmp_path / "prod-stack")], capture_output=True, text=True, timeout=120)   # dry run
    out = r.stdout + r.stderr
    assert "RESULT=" in r.stdout and "mode=dry-run" in r.stdout, out[-800:]
    assert "Traceback" not in out and "site" not in out.replace(str(tmp_path), ""), out[-800:]
    # a drill without site/hosts compared nothing: NOT CHECKED, never "safe" (Prism ec87f37cfd89, operator 12-06 19:46).
    # The applied drill refuses before any step (PATH holds no docker, so a regression cannot reach one); the dry run
    # says NOT CHECKED and runs.
    nobin = tmp_path / "nobin"
    nobin.mkdir()
    drill = [sys.executable, str(co / "gbrain-rollback"), "--host-file", str(hf), "--stack-dir", str(run), "--drill"]
    r = subprocess.run([*drill, "--apply"], capture_output=True, text=True, timeout=120,
                       env={**os.environ, "PATH": str(nobin)})
    assert r.returncode == 2 and "NOT CHECKED" in r.stderr and "RESULT=" not in r.stdout, r.stdout[-400:] + r.stderr[-400:]
    r = subprocess.run(drill, capture_output=True, text=True, timeout=120)
    assert "DRILL-CHECK=not-checked" in r.stderr and "mode=dry-run" in r.stdout, r.stdout[-400:] + r.stderr[-400:]
    if shutil.which("docker"):
        r = subprocess.run([sys.executable, str(co / "gbrainctl"), "compose", "--host-file", str(hf), "--stack-dir",
                            str(run), "--", "config", "-q"], capture_output=True, text=True)
        if not _no_compose(r.stderr):
            assert r.returncode == 0, r.stderr[-400:]
    r = subprocess.run([sys.executable, str(co / "gbrainctl"), "render", "--host-file", str(hf), "--stack-dir",
                        str(run)], capture_output=True, text=True)
    assert r.returncode != 0 and "site/site.toml" in r.stderr, r.stdout + r.stderr   # render needs the site, by name


# ---- t_83265297: scheduled upkeep (the serve's idle tick never comes under the agents' ~20 s recall traffic) --------
def _cron_hours(expr: str) -> set[int]:
    minute, hour = expr.split()[:2]
    out: set[int] = set()
    for part in hour.split(","):
        a, _, b = part.partition("-")
        out.update(range(int(a), int(b or a) + 1))
    return out


def test_upkeep_ticks_hourly_and_never_overlaps_the_nightly_sync():
    up, ns = gbrainjob.JOBS["upkeep"], gbrainjob.JOBS["nightly-sync"]
    hours = _cron_hours(up["cron"])
    assert up["cron"].split()[0] == "0" and up["cron"].split()[2:] == ["*", "*", "*"]
    ns_start = int(ns["cron"].split()[1]) * 60 + int(ns["cron"].split()[0])
    ns_end = ns_start + ns["timeout"] // 60 + 1
    for h in hours:                     # a run started at h:00 is killed (timeout + TERM grace) before the sync starts
        start = h * 60
        end = start + (up["timeout"] + gbrainjob.TERM_GRACE_S) / 60
        assert end <= ns_start or start >= ns_end, (h, end, ns_start)
    gaps = sorted(hours) + [min(hours) + 24]          # a round due at any minute waits at most this long for a tick
    assert max(b - a for a, b in zip(gaps, gaps[1:])) <= 3, hours


FAKE_GBRAIN = r'''#!/usr/bin/env python3
"""fake gbrain for jobs/upkeep.sh: cfg.json beside it = {outcome, rc, status, keyed, cap, set_sticks, ...}."""
import json, sys, time
from pathlib import Path
d = Path(__file__).parent
cfg = json.loads((d / "cfg.json").read_text())
with open(d / "calls", "a") as f:
    f.write(" ".join(sys.argv[1:]) + "\n")
a = sys.argv[1:]
capf = d / "cap"
cap = float(capf.read_text()) if capf.exists() else cfg.get("cap", 1)
if a[:2] == ["maintain", "--status"]:
    if cfg.get("status_sleep"):                # a hung status call
        import time; time.sleep(cfg["status_sleep"])
    s = cfg.get("status")
    if s is None:
        print("not json"); sys.exit(0)
    print(json.dumps({**s, "embed_daily_cap_usd": cap if cfg.get("keyed") else None})); sys.exit(0)
if a[:2] == ["config", "set"]:
    if a[2] == "transcripts.archive.enabled":
        if cfg.get("archive_sticks", True):
            (d / "archive").write_text(a[3])
    elif cfg.get("set_sticks", True):
        capf.write_text(a[3])
    sys.exit(0)
if a[:2] == ["maintain", "--unattended"]:
    (d / "unattended_at").write_text(repr(time.time()))
    if cfg.get("sleep"):                       # a round slice that outlasts its budget (dies on the TERM)
        import time; time.sleep(cfg["sleep"])
    o = cfg.get("outcome")
    print(json.dumps(o) if o is not None else "not json"); sys.exit(cfg.get("rc", 0))
sys.exit(64)
'''

FAKE_PSQL = r'''#!/usr/bin/env python3
"""fake psql: `-c` answers upkeep.sh's queries from cfg.json beside it (persisted = maintenance.last_run, missing = no
row; psql_rc = every query fails); stdin mode is gbrainjob's DbLock coprocess (every advisory lock is granted)."""
import json, sys
from pathlib import Path
d = Path(__file__).parent
if "-c" in sys.argv:
    cfg = json.loads((d / "cfg.json").read_text()) if (d / "cfg.json").exists() else {}
    q = sys.argv[-1]
    with open(d / "calls", "a") as f:
        f.write("psql " + q + "\n")
    if cfg.get("psql_rc"):
        sys.exit(cfg["psql_rc"])
    if "from sources where id <>" in q:
        own = q.split("'")[1]
        print(len([i for i in cfg.get("source_ids", "default").split(",") if i and i != own])); sys.exit(0)
    if "from sources where local_path" in q:
        print(len([i for i in cfg.get("local_ids", "").split(",") if i])); sys.exit(0)
    if "transcripts.archive.enabled" in q:
        if cfg.get("archive_psql_rc"):
            sys.exit(cfg["archive_psql_rc"])
        v = (d / "archive").read_text() if (d / "archive").exists() else cfg.get("archive")
        print("f" if v is None else "t" if v == "false" else "f"); sys.exit(0)
    if cfg.get("persisted") is not None:
        p = cfg["persisted"]
        print(p if isinstance(p, str) else json.dumps(p))
    sys.exit(0)
cfg = json.loads((d / "cfg.json").read_text()) if (d / "cfg.json").exists() else {}
for line in sys.stdin:
    if "pg_try_advisory_lock" in line:
        if any(f", {k})" in line for k in cfg.get("down_keys", [])):
            sys.exit(2)                        # the database is unreachable for this lock
        print("t", flush=True)
    elif "pg_locks" in line:
        print("1", flush=True)
    elif line.strip() == "\\q":
        break
'''


def _fake_bin(b: Path, cfg: dict) -> Path:
    b.mkdir(parents=True, exist_ok=True)
    for name, body in (("gbrain", FAKE_GBRAIN), ("psql", FAKE_PSQL)):
        (b / name).write_text(body)
        (b / name).chmod(0o755)
    (b / "cfg.json").write_text(json.dumps(cfg))
    return b


_SAME = object()


def _upkeep(tmp_path, outcome=None, gbrain_rc=0, status="ok", persisted=_SAME, busy=None, keyed=False, cap=0,
            set_sticks=True, psql_rc=0, embed_usd=None, stale_h=None, closed_h=None, local_ids="", archive="false",
            archive_sticks=True, archive_psql_rc=0, site_archive=None, source_ids="default", receipts=None):
    """Run jobs/upkeep.sh against a fake gbrain + psql. status="ok" = a clean `maintain --status` for the record the
    run leaves (the outcome's, else `persisted`); None = unreadable; a dict = that status. `persisted` (the row psql
    reads) defaults to the outcome's record; closed_h seeds the job's own last-clean stamp that many hours ago."""
    st = tmp_path / "state"
    st.mkdir(parents=True, exist_ok=True)
    if closed_h is not None:
        (st / "upkeep-closed-at").write_text(_iso(closed_h) + "\n")
    if persisted is _SAME:
        persisted = (outcome or {}).get("record")
    rec = (outcome or {}).get("record") or persisted
    if status == "ok":
        status = _upkeep_status(rec) if isinstance(rec, dict) else {"state": "never", "last_run": None, "steps": []}
    b = _fake_bin(tmp_path / "bin", {"outcome": outcome, "rc": gbrain_rc, "status": status, "persisted": persisted,
                                     "keyed": keyed, "cap": cap, "set_sticks": set_sticks, "psql_rc": psql_rc,
                                     "local_ids": local_ids, "archive": archive, "archive_sticks": archive_sticks,
                                     "archive_psql_rc": archive_psql_rc, "source_ids": source_ids})
    env = {**os.environ, "GBRAIN_STATE_DIR": str(st), "GBRAIN_BIN": str(b / "gbrain"), "GBRAIN_PSQL": str(b / "psql")}
    for k in ("GBRAINJOB_BRAIN_LOCK_BUSY", "GBRAIN_UPKEEP_EMBED_DAILY_USD", "GBRAIN_UPKEEP_STALE_H",
              "GBRAIN_UPKEEP_TRANSCRIPTS_ARCHIVE", "GBRAINJOB_DEADLINE", "GBRAIN_RECEIPTS_DIR", "GBRAIN_UPKEEP_OWN_SOURCE"):
        env.pop(k, None)
    if receipts is not None:
        env["GBRAIN_RECEIPTS_DIR"] = str(receipts)
    if site_archive is not None:
        env["GBRAIN_UPKEEP_TRANSCRIPTS_ARCHIVE"] = site_archive
    if busy:
        env["GBRAINJOB_BRAIN_LOCK_BUSY"] = busy
    if embed_usd is not None:
        env["GBRAIN_UPKEEP_EMBED_DAILY_USD"] = embed_usd
    if stale_h is not None:
        env["GBRAIN_UPKEEP_STALE_H"] = str(stale_h)
    r = subprocess.run(["bash", str(STACK / "cron" / "jobs" / "upkeep.sh")], env=env, capture_output=True, text=True,
                       timeout=60)
    calls = (b / "calls").read_text().splitlines() if (b / "calls").exists() else []
    return r, calls


def _iso(age_h: float) -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(time.time() - age_h * 3600))


def _z(iso_ms: str) -> str:
    """A record time as the job prints it (seconds, Z)."""
    return iso_ms[:19] + "Z"


def _rec(age_h=0.0, steps=(), cursor=None, status="ok", failures=()):
    at = _iso(age_h)
    return {"at": at, "runner": "cron", "status": status, "steps": list(steps), "held": [], "cursor": cursor,
            "next_due_at": at, "consecutive_failures": list(failures)}


def _upkeep_status(rec, state="ok", failing=None):
    """`gbrain maintain --status --json` for a persisted record (src/core/maintenance/status.ts base fields)."""
    return {"state": state, "message": "m", "runner": rec["runner"], "last_run": rec["at"], "steps": rec["steps"],
            "held": [], "next_due_at": rec["next_due_at"], "failing": failing, "parked": []}


def _ran(rec, rc=0):
    return {"status": "ran", "exit": rc, "message": "Upkeep ran.", "record": rec}


def _not_due(rec):
    return {"status": "not_due", "exit": 0, "message": "not due", "record": rec}


def _fail(*names, code="x"):
    return [{"name": n, "scope": "default", "status": "fail", "code": code} for n in names]


UNATTENDED = "maintain --unattended --runner cron --json"


def test_upkeep_runs_maintain_unattended_as_runner_cron(tmp_path):
    rec = _rec(steps=[{"name": "extract", "scope": "default", "status": "ok"},
                      {"name": "lint", "scope": "default", "status": "ok"}])
    (tmp_path / "receipts").mkdir()
    r, calls = _upkeep(tmp_path, _ran(rec), receipts=tmp_path / "receipts")
    assert r.returncode == 0, r.stdout + r.stderr
    assert [c for c in calls if not c.startswith("psql")] == ["maintain --status --json", UNATTENDED]
    assert calls[0] == "psql select count(*) from sources where id <> 'default'"     # the archive-source refusal first
    assert calls[1] == "psql select count(*) from sources where local_path is not null"
    assert "transcripts.archive.enabled" in calls[2]                            # then the archive switch
    eff = _effect(r.stdout)
    assert (eff["status"], eff["runner"], eff["steps"], eff["phases_failed"], eff["round_open"]) == ("ran", "cron", 2, [],
                                                                                                      False)
    assert eff["closed_at"] == _z(rec["at"]) and "no_clean_round_h" not in eff
    assert (tmp_path / "state" / "upkeep-closed-at").read_text().strip() == _z(rec["at"])
    assert (tmp_path / "receipts" / "upkeep.closed-at").read_text().strip() == _z(rec["at"])   # the watch's copy


def _iso_in(secs: float) -> str:
    t = time.time() + secs
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(t)) + f".{int(t % 1 * 1000):03d}Z"


def test_upkeep_keeps_the_round_on_its_hour(tmp_path, monkeypatch):
    """t_18c22441: last round started at HH:00:01.9, so next_due_at is HH:00:01.9 the next day; the tick reaches the
    check at HH:00:00.5. The job waits for the due instant and calls maintain after it (due, same hour). A tick an hour
    early ((H-1):00, next_due_at 3600 s ahead) does not wait: maintain is called at once and answers not_due."""
    for sub, ahead, waits in (("due", 1.4, True), ("hour_early", 3600, False)):
        rec = {**_rec(age_h=24), "next_due_at": _iso_in(ahead)}
        due = time.time() + ahead
        t0 = time.time()
        r, calls = _upkeep(tmp_path / sub, _ran(_rec()) if waits else _not_due(rec), status=_upkeep_status(rec),
                           persisted=rec, closed_h=20)
        assert r.returncode == 0, r.stdout + r.stderr
        assert [c for c in calls if not c.startswith("psql")] == ["maintain --status --json", UNATTENDED], calls
        called = float((tmp_path / sub / "bin" / "unattended_at").read_text())
        log = (tmp_path / sub / "state" / "upkeep.log").read_text()
        if waits:
            assert called >= due and called - due < 1.0, (called, due)        # after the due instant, same tick
            assert "waited" in log and _effect(r.stdout)["status"] == "ran"
        else:
            assert called - t0 < 10 and "waited" not in log, (called - t0, log)
            assert _effect(r.stdout)["status"] == "not_due"
    # a due time past the cap is not waited for (DUE_WAIT_S; the deadline bound is the same comparison)
    monkeypatch.setenv("GBRAIN_UPKEEP_DUE_WAIT_S", "2")
    rec = {**_rec(age_h=24), "next_due_at": _iso_in(5)}
    t0 = time.time()
    r, calls = _upkeep(tmp_path / "cap", _not_due(rec), status=_upkeep_status(rec), persisted=rec, closed_h=20)
    log = (tmp_path / "cap" / "state" / "upkeep.log").read_text()
    assert "waited" not in log and time.time() - t0 < 5 and _effect(r.stdout)["status"] == "not_due", log


def test_upkeep_exit_says_whether_a_clean_round_closed_within_stale_h(tmp_path):
    """Exit 1 = no clean round within 30 h (what the watch pages on). A failed phase, an open round, a refusal or a
    skip is not clean but is no failure by itself: it is in EFFECT only."""
    ok, _ = _upkeep(tmp_path / "a", _not_due(_rec(age_h=20)))
    assert ok.returncode == 0, ok.stdout
    old = _rec(age_h=43.5)
    stale, _ = _upkeep(tmp_path / "b", _not_due(old))
    eff = _effect(stale.stdout)
    assert stale.returncode == 1 and eff["no_clean_round_h"] == 30 and eff["closed_at"] == _z(old["at"]), stale.stdout
    assert stale.stdout.strip().splitlines()[-1] == ("gbrain upkeep: no clean round closed within 30 h; failed in the "
                                                     "last round: none recorded")
    opened = _rec(cursor={"round_started_at": _iso(40), "done": ["global"]})         # an open round is never clean
    for sub, closed_h, want in (("c", None, 1), ("d", 10, 0), ("e", 40, 1)):
        r, _ = _upkeep(tmp_path / sub, _ran(opened), closed_h=closed_h)
        assert r.returncode == want and _effect(r.stdout)["round_open"] is True, (sub, r.stdout)
    failed = {**_rec(steps=_fail("extract")), "status": "partial"}                  # a failed phase, stamp 2 h old
    r, _ = _upkeep(tmp_path / "f", _ran(failed, 1), gbrain_rc=1, closed_h=2)
    eff = _effect(r.stdout)
    assert r.returncode == 0 and eff["phases_failed"] == ["extract"] and eff["closed_age_h"] >= 2, r.stdout
    assert (tmp_path / "f" / "state" / "upkeep-closed-at").read_text().strip() != _z(failed["at"])   # not clean


def test_upkeep_backed_off_or_parked_step_is_not_a_clean_round(tmp_path):
    rec = _rec(steps=[{"name": "extract", "scope": "default", "status": "skipped", "reason": "backed_off"},
                      {"name": "cycle", "scope": "default", "status": "skipped", "reason": "parked"},
                      {"name": "lint", "scope": "default", "status": "ok"}])
    r, _ = _upkeep(tmp_path, _ran(rec), closed_h=26)
    eff = _effect(r.stdout)
    assert r.returncode == 0 and eff["phases_failed"] == ["cycle", "extract"] and eff["closed_age_h"] >= 26, r.stdout
    r, _ = _upkeep(tmp_path / "b", _ran(rec), closed_h=31)
    assert r.returncode == 1 and "failed in the last round: cycle, extract" in r.stdout, r.stdout


def test_upkeep_a_record_whose_at_is_not_a_time_is_unreadable_and_still_graded(tmp_path):
    """Reader R4: a parseable record with a bad `at` ended with no EFFECT. Every path ends with one."""
    for sub, persisted in (("bad_at", {**_rec(), "at": "not a time"}), ("naive", {**_rec(), "at": "2026-12-07T01:00:00"}),
                           ("steps", {**_rec(), "steps": "x"}), ("not_json", "{"), ("list", [1])):
        r, _ = _upkeep(tmp_path / sub, {"status": "skipped", "code": "cycle_already_running"}, persisted=persisted,
                       closed_h=1)
        eff = _effect(r.stdout)
        assert eff["unchecked"] == "record_unreadable" and r.returncode == 0, (sub, r.stdout)
    r, _ = _upkeep(tmp_path / "none", None)                   # no outcome, no record, never closed
    eff = _effect(r.stdout)
    assert r.returncode == 1 and (eff["status"], eff["unchecked"]) == ("other", "no_outcome"), r.stdout


def test_upkeep_grader_failure_still_prints_one_effect(tmp_path):
    """No path ends without an EFFECT line: a broken grader (python3 missing at grading time) prints the fixed one."""
    b = tmp_path / "pybin"
    b.mkdir()
    (b / "python3").write_text(f'#!/bin/sh\ncase "$1" in -) cat >/dev/null; exit 3;; *) exec {sys.executable} "$@";; esac\n')
    (b / "python3").chmod(0o755)
    st = tmp_path / "state"
    fb = _fake_bin(tmp_path / "bin", {"outcome": _ran(_rec()), "status": _upkeep_status(_rec())})
    env = {**os.environ, "PATH": f"{b}:{os.environ['PATH']}", "GBRAIN_STATE_DIR": str(st), "GBRAIN_BIN": str(fb / "gbrain"),
           "GBRAIN_PSQL": str(fb / "psql")}
    env.pop("GBRAINJOB_DEADLINE", None)
    r = subprocess.run(["bash", str(STACK / "cron" / "jobs" / "upkeep.sh")], env=env, capture_output=True, text=True,
                       timeout=60)
    assert r.returncode == 1 and _effect(r.stdout) == {"status": "other", "unchecked": "grader_failed"}, r.stdout


def test_upkeep_skips_are_graded_on_the_persisted_record(tmp_path):
    """A skip (the brain-write lock busy, write_capacity_backpressure, cycle_already_running) carries no record: the
    persisted one is read and graded like any other tick."""
    fresh, stale = _rec(age_h=2), _rec(age_h=43)
    r, calls = _upkeep(tmp_path / "busy", None, busy="nightly-sync pid 7 since x", persisted=fresh)
    eff = _effect(r.stdout)
    assert r.returncode == 0 and (eff["status"], eff["code"]) == ("skipped", "brain_lock_busy"), r.stdout
    assert calls == ["psql select value from config where key = 'maintenance.last_run'"], calls   # nothing else ran
    for code in ("write_capacity_backpressure", "cycle_already_running"):
        skip = {"status": "skipped", "exit": 0, "code": code, "message": "skipped"}
        ok, _ = _upkeep(tmp_path / code / "a", skip, persisted=fresh)
        assert ok.returncode == 0 and _effect(ok.stdout)["code"] == code, ok.stdout
        r, _ = _upkeep(tmp_path / code / "b", skip, persisted=stale)
        assert r.returncode == 1 and _effect(r.stdout)["closed_at"] == _z(stale["at"]), r.stdout
        r, _ = _upkeep(tmp_path / code / "d", skip, persisted=None)          # no record at all: nothing ever closed
        assert r.returncode == 1 and "closed_at" not in _effect(r.stdout), r.stdout


def test_upkeep_sets_the_embed_cap_to_the_site_value_before_it_runs(tmp_path):
    """By default upkeep spends nothing metered: maintenance.embed_daily_usd is 0 before the round."""
    rec = _rec()
    r, calls = _upkeep(tmp_path / "a", _ran(rec), keyed=True, cap=1)
    assert r.returncode == 0 and _effect(r.stdout)["embed_cap_usd"] == 0, r.stdout
    assert calls[3:7] == ["maintain --status --json", "config set maintenance.embed_daily_usd 0",
                          "maintain --status --json", UNATTENDED], calls
    for sub, kw, code in (("b", {"keyed": True, "cap": 1, "set_sticks": False}, "embed_cap_not_set"),
                          ("d", {"embed_usd": "lots"}, "embed_cap_invalid"), ("s", {"status": None}, "embed_cap_unchecked")):
        r, calls = _upkeep(tmp_path / sub, _ran(rec), persisted=rec, closed_h=1, **kw)
        assert (r.returncode, _effect(r.stdout)["code"]) == (0, code) and UNATTENDED not in calls, (sub, r.stdout)
    r, calls = _upkeep(tmp_path / "c", _ran(rec), keyed=True, cap=0, embed_usd="0.5")   # the one site value turns it on
    assert r.returncode == 0 and "config set maintenance.embed_daily_usd 0.5" in calls, r.stdout
    r, calls = _upkeep(tmp_path / "e", _ran(rec), keyed=False)                 # keyless brain: no cap to set
    assert r.returncode == 0 and not any(c.startswith("config set maint") for c in calls), calls


def test_upkeep_refuses_a_brain_with_any_source_but_its_own(tmp_path):
    """Operator round 7, item 2: a brain with an archive (any source other than the site's own, archived or not) is not
    supported: refused by name before anything is written, the source id never echoed."""
    for sub, kw, code in (("arc", {"source_ids": "default,conversations"}, "archive_source_present"),
                          ("only_other", {"source_ids": "conversations"}, "archive_source_present"),
                          ("local", {"local_ids": "default"}, "source_has_local_path"),
                          ("down", {"psql_rc": 2}, "sources_unchecked")):
        r, calls = _upkeep(tmp_path / sub, _ran(_rec()), persisted=None if sub == "down" else _rec(), **kw)
        eff = _effect(r.stdout)
        assert (eff["status"], eff["code"]) == ("refused", code), (sub, r.stdout)
        assert UNATTENDED not in calls and not any(c.startswith("config") for c in calls), (sub, calls)
        assert "conversations" not in r.stdout
    st = tmp_path / "own"
    r, calls = _upkeep(st, _ran(_rec()), source_ids="")                     # an empty brain: nothing to refuse
    assert r.returncode == 0 and UNATTENDED in calls, r.stdout


def test_upkeep_holds_the_archive_switch_at_exactly_false(tmp_path):
    """Item 2: the switch is compared as the exact stored string after the job set it (the reader's `fa lse` passed the
    shell's whitespace strip and read as on at run time)."""
    rec = _rec()
    for sub, stored in (("unset", None), ("spaced", "fa lse"), ("upper", "FALSE"), ("pad", " false"), ("off", "off"),
                        ("zero", "0"), ("true", "true")):
        r, calls = _upkeep(tmp_path / sub, _ran(rec), archive=stored)
        assert r.returncode == 0 and "config set transcripts.archive.enabled false" in calls, (sub, calls)
        assert calls.index("config set transcripts.archive.enabled false") < calls.index(UNATTENDED)
        assert (tmp_path / sub / "bin" / "archive").read_text() == "false"
    r, calls = _upkeep(tmp_path / "exact", _ran(rec), archive="false")         # already exactly false: nothing written
    assert r.returncode == 0 and not any("transcripts.archive" in c for c in calls if c.startswith("config")), calls
    for sub, kw, code in (("sticky", {"archive": "fa lse", "archive_sticks": False}, "archive_not_off"),
                          ("unreadable", {"archive_psql_rc": 2}, "archive_unchecked"),
                          ("site_on", {"site_archive": "on"}, "archive_site_value_not_off"),
                          ("site_spaced", {"site_archive": "of f"}, "archive_site_value_not_off")):
        r, calls = _upkeep(tmp_path / sub, _ran(rec), persisted=rec, **kw)
        assert _effect(r.stdout)["code"] == code and UNATTENDED not in calls, (sub, r.stdout)


def test_upkeep_prints_only_listed_words(tmp_path):
    """Item 4: codes and phase names come from fixed lists in the script; anything else prints `other` (the reader got
    an identifier-shaped marker through a pattern). Times are re-formatted, never echoed."""
    mark = "SYNTHETIC_MARKER_7"
    rec = {**_rec(steps=[{"name": mark, "scope": mark, "status": "fail", "code": mark},
                         {"name": "extract", "scope": "default", "status": "fail", "code": mark}]),
           "status": "failed", "runner": mark}
    r, _ = _upkeep(tmp_path / "a", {"status": "ran", "exit": 1, "code": mark, "message": mark, "record": rec}, gbrain_rc=1,
                   closed_h=1)
    eff = _effect(r.stdout)
    assert mark not in r.stdout and eff["code"] == "other" and eff["runner"] == "other", r.stdout
    assert eff["phases_failed"] == ["extract", "other"], r.stdout
    r, _ = _upkeep(tmp_path / "b", {"status": mark, "code": "x " + mark}, persisted={**_rec(), "at": _iso(1)[:19] + "Z"})
    assert mark not in r.stdout and _effect(r.stdout)["status"] == "other", r.stdout
    for sub, kw in (("usd", {"embed_usd": "999" + mark}), ("busy", {"busy": mark}), ("site", {"site_archive": mark})):
        r, _ = _upkeep(tmp_path / sub, _ran(_rec()), **kw)
        assert mark not in r.stdout, (sub, r.stdout)
    assert set(re.findall(r'"([a-z_-]+)"', (STACK / "cron" / "jobs" / "upkeep.sh").read_text().split("PHASES = ")[1]
                          .split("}")[0])) == _watch_mod().UPKEEP_PHASES


def test_upkeep_log_is_private_and_cut_to_one_mb(tmp_path):
    """Item 4: $STATE/upkeep.log is 0600 and cut to its last 1 MB at the start of a run."""
    st = tmp_path / "state"
    st.mkdir(parents=True)
    log = st / "upkeep.log"
    log.write_bytes(b"a" * (3 << 20) + b"TAIL")
    log.chmod(0o644)
    r, _ = _upkeep(tmp_path, _ran(_rec()))
    assert r.returncode == 0
    data = log.read_bytes()
    assert oct(log.stat().st_mode & 0o777) == "0o600" and len(data) <= (1 << 20) + 65536 and b"TAIL" in data
    (tmp_path / "fresh" / "state").mkdir(parents=True)
    r, _ = _upkeep(tmp_path / "fresh", _ran(_rec()))
    assert oct((tmp_path / "fresh" / "state" / "upkeep.log").stat().st_mode & 0o777) == "0o600"


def _watch_mod():
    return load("gbrain_stack_watch_upkeep", STACK / "gbrain-stack-watch")


def test_watch_grades_the_upkeep_result():
    assert set(_watch_mod().PERIOD_GRACE_S) == set(gbrainjob.JOBS)


# Review C: the nightly import and upkeep share ONE lock gbrainjob holds for the whole run, in either order.
FAKE_JOB = """#!/bin/bash
echo "$JOB start $(date +%s.%N) busy=${GBRAINJOB_BRAIN_LOCK_BUSY:-}" >> "$EVENTS"
[ -n "${GBRAINJOB_BRAIN_LOCK_BUSY:-}" ] && { echo "EFFECT {\\"status\\": \\"skipped\\"}"; exit 0; }
sleep "$SLEEP"
echo "$JOB end $(date +%s.%N)" >> "$EVENTS"
"""

RUN_GBRAINJOB = """import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("gbrainjob", sys.argv[1])
spec = importlib.util.spec_from_loader("gbrainjob", loader)
g = importlib.util.module_from_spec(spec)
loader.exec_module(g)
job, wait, timeout = sys.argv[2], float(sys.argv[3]), int(sys.argv[4])
g.JOBS[job].update(brain_lock_wait=wait, timeout=timeout)
g.BRAIN_LOCK_POLL_S = 0.2
g.TERM_GRACE_S = 0
sys.exit(g.main(["run", job]))
"""


def _job_env(tmp_path):
    jobs, b = tmp_path / "jobs", _fake_bin(tmp_path / "bin", {})
    jobs.mkdir(exist_ok=True)
    for j in ("nightly-sync", "upkeep"):
        (jobs / f"{j}.sh").write_text(FAKE_JOB)
    (tmp_path / "run.py").write_text(RUN_GBRAINJOB)
    env = {**os.environ, "GBRAIN_STATE_DIR": str(tmp_path / "state"), "GBRAIN_JOBS_DIR": str(jobs),
           "PATH": f"{b}:{os.environ['PATH']}", "EVENTS": str(tmp_path / "events")}
    env.pop("GBRAIN_RECEIPTS_DIR", None)
    return env


def _start(tmp_path, env, job, wait, timeout=600, sleep=2.0):
    return subprocess.Popen([sys.executable, str(tmp_path / "run.py"), str(STACK / "cron" / "gbrainjob"), job,
                             str(wait), str(timeout)], env={**env, "JOB": job, "SLEEP": str(sleep)},
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)


def _events(tmp_path):
    ev = {}
    for line in (tmp_path / "events").read_text().splitlines():
        job, what, at, *rest = line.split()
        ev[(job, what)] = (float(at), rest)
    return ev


def _wait_started(tmp_path, job):
    for _ in range(100):
        if (tmp_path / "events").exists() and f"{job} start" in (tmp_path / "events").read_text():
            return
        time.sleep(0.05)
    raise AssertionError(f"{job} never started")


def test_import_waits_for_a_running_upkeep_then_runs(tmp_path):
    env = _job_env(tmp_path)
    up = _start(tmp_path, env, "upkeep", 0, sleep=2)
    _wait_started(tmp_path, "upkeep")
    ns = _start(tmp_path, env, "nightly-sync", 30, sleep=0.1)
    assert up.wait(30) == 0 and ns.wait(30) == 0, (up.stdout.read(), ns.stdout.read())
    ev = _events(tmp_path)
    assert ev[("nightly-sync", "start")][0] >= ev[("upkeep", "end")][0], ev       # never beside the round


def test_import_fails_by_name_when_upkeep_holds_the_lock_past_its_wait(tmp_path):
    env = _job_env(tmp_path)
    up = _start(tmp_path, env, "upkeep", 0, sleep=4)
    _wait_started(tmp_path, "upkeep")
    ns = _start(tmp_path, env, "nightly-sync", 1, sleep=0.1)
    out = ns.communicate(timeout=30)[0]
    assert ns.returncode == 1 and "waited 1.0 s for the brain-write lock, held by upkeep pid" in out, out
    rec = json.loads((tmp_path / "state" / "results" / "nightly-sync.json").read_text())
    assert rec["result"] == "fail" and "held by upkeep" in rec["tail"][0]
    assert ("nightly-sync", "start") not in _events(tmp_path)                     # the import never started
    assert up.wait(30) == 0


def test_upkeep_yields_to_a_running_import(tmp_path):
    env = _job_env(tmp_path)
    ns = _start(tmp_path, env, "nightly-sync", 900, sleep=2)
    _wait_started(tmp_path, "nightly-sync")
    up = _start(tmp_path, env, "upkeep", 0, sleep=2)
    assert up.wait(30) == 0 and ns.wait(30) == 0
    ev = _events(tmp_path)
    assert " ".join(ev[("upkeep", "start")][1]).startswith("busy=nightly-sync pid "), ev  # ran only to grade, named the holder
    assert ("upkeep", "end") not in ev and ev[("upkeep", "start")][0] < ev[("nightly-sync", "end")][0]


def test_the_job_timeout_clock_covers_the_lock_wait(tmp_path):
    env = _job_env(tmp_path)
    up = _start(tmp_path, env, "upkeep", 0, sleep=2)
    _wait_started(tmp_path, "upkeep")
    ns = _start(tmp_path, env, "nightly-sync", 30, timeout=4, sleep=30)          # waits ~2 s, then 4 s total
    ns.wait(60)
    up.wait(30)
    rec = json.loads((tmp_path / "state" / "results" / "nightly-sync.json").read_text())
    assert rec["result"] == "fail" and 2.5 <= rec["secs"] <= 4.5, rec            # not wait + 4 s
    for j, spec in gbrainjob.JOBS.items():                    # the shipped table: the wait never eats the job's own time
        if spec.get("brain_lock_wait"):
            assert spec["timeout"] >= spec["brain_lock_wait"] + 3600, j
    assert gbrainjob.JOBS["upkeep"]["brain_lock_wait"] == 0 and gbrainjob.JOBS["nightly-sync"]["brain_lock_wait"] > 0
    assert "nightly-sync.lock" not in (STACK / "cron" / "jobs" / "upkeep.sh").read_text()   # no test-and-drop left


# ---- t_83265297 round 7: upkeep pages for exactly two things, each once per episode --------------------------------
class _SimTime:
    """The watch's `time` module with a settable clock (the watch reads time.time, strftime and localtime)."""

    def __init__(self, now: float):
        self.now = now

    def time(self) -> float:
        return self.now

    def strftime(self, fmt, t=None):
        return time.strftime(fmt, time.localtime(self.now) if t is None else t)

    def localtime(self, t=None):
        return time.localtime(self.now if t is None else t)


def _sim_ticks(watch, monkeypatch, capsys, kinds, hours=80, clean_at=(0, 40)):
    """Hourly upkeep ticks against the watch on a simulated clock. kinds cycles over the ticks; a tick in clean_at (and
    every `ok` kind) is a clean round: the job moves <receipts_dir>/upkeep.closed-at to it, as jobs/upkeep.sh does.
    Every other tick writes a FAILED receipt (the adversarial case: the watch must not page per tick). Returns
    [(hour, page text)] for every run that paged."""
    mod, _, rd = watch
    rd.mkdir(exist_ok=True)
    base = float(int(time.time()) - 200 * 3600)          # whole seconds: the stamp is written to the second
    sim = _SimTime(base)
    monkeypatch.setattr(mod, "time", sim)
    (rd / "ARMED-AT").write_text("")
    os.utime(rd / "ARMED-AT", (base, base))
    pages = []
    for h in range(hours + 1):
        sim.now = now = base + h * 3600
        for job in mod.PERIOD_GRACE_S:
            if job != "upkeep":
                (rd / f"{job}.json").write_text(json.dumps({"result": "ok"}))
                os.utime(rd / f"{job}.json", (now, now))
        kind = "ok" if h in clean_at else kinds[h % len(kinds)]
        phases = {"A": ["extract"], "A+B": ["extract", "lint"], "backoff": ["extract"], "x": ["extract"],
                  "y": ["extract"], "odd": ["SYNTHETIC_MARKER_7"]}.get(kind, [])
        if kind == "ok":
            (rd / "upkeep.closed-at").write_text(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)) + "\n")
            rec = {"result": "ok", "rc": 0, "effect": {"status": "ran", "phases_failed": []}, "tail": []}
        elif kind == "kill":
            rec = {"result": "fail", "rc": 124, "effect": {}, "tail": ["gbrainjob: upkeep killed at its 5100 s timeout"]}
        elif kind == "lock":
            rec = {"result": "fail", "rc": 1, "effect": {}, "tail": ["gbrainjob: database unreachable for the job lock"]}
        elif kind == "exit0":
            rec = {"result": "ok", "rc": 0, "effect": {"status": "not_due", "phases_failed": []}, "tail": []}
        else:
            rec = {"result": "fail", "rc": 1, "effect": {"status": "ran", "code": kind, "phases_failed": phases},
                   "tail": [f"  not clean: {p}" for p in phases]}
        (rd / "upkeep.json").write_text(json.dumps({"job": "upkeep", "ended": f"h{h}", **rec}))
        os.utime(rd / "upkeep.json", (now, now))
        rc, out = _run_watch(mod, capsys)
        if rc:
            pages.append((h, out))
    return pages


@pytest.mark.parametrize("kinds,phases", [
    (["A", "A"], "extract"),
    (["A+B", "A", "A"], "extract"),            # cycles A,A+B,A; the page names the last round's (h31, h71: A)
    (["A", "backoff"], "extract"),             # failing, then backed off
    (["x", "y"], "extract"),                   # the phase's failure text changing x to y
    (["kill", "exit0"], "none recorded"),      # a wrapper kill, then a child exit 0
    (["lock"], "none recorded"),               # the database lock unreachable
    (["odd"], "other"),                        # a phase name not on the fixed list
])
def test_upkeep_pages_once_at_30_h_without_a_clean_round(watch, monkeypatch, capsys, kinds, phases):
    """Operator round 7, item 1: zero pages inside 30 h, one page at 30 h without a clean round, none after until a
    clean round and a new 30 h (clean rounds at h0 and h40: pages at h31 and h71 only)."""
    pages = _sim_ticks(watch, monkeypatch, capsys, kinds)
    assert [h for h, _ in pages] == [31, 71], pages
    for _, out in pages:
        assert out.count("\n  ") == 1 and "gbrain upkeep: no clean round closed in 30 h (last clean " in out, out
        assert out.rstrip().endswith(f"failed in the last round: {phases}"), out
        assert "SYNTHETIC_MARKER" not in out and "cron job upkeep fail" not in out, out


def test_upkeep_with_a_clean_round_between_failures_never_pages(watch, monkeypatch, capsys):
    """A, ok, A: a clean round every other hour, so 30 h never passes without one."""
    assert _sim_ticks(watch, monkeypatch, capsys, ["A", "ok", "A"]) == []


def test_upkeep_never_closed_counts_from_the_arm_time(watch, monkeypatch, capsys):
    """No upkeep.closed-at (never closed, or the file deleted): the 30 h count from ARMED-AT; one page, key `none`."""
    pages = _sim_ticks(watch, monkeypatch, capsys, ["A"], hours=40, clean_at=())
    assert [h for h, _ in pages] == [31] and "(last clean none)" in pages[0][1], pages


def test_upkeep_that_stops_reporting_pages_once(watch, monkeypatch, capsys):
    """Item 1(a): the job has not reported in 30 h: the receipt rule every job has, once per episode, whatever the
    last receipt said; beside it the no-clean-round page, also once."""
    mod, _, rd = watch
    _sim_ticks(watch, monkeypatch, capsys, ["A"], hours=2)           # clean at h0, receipts until h2
    sim = mod.time
    out = []
    for h in range(3, 40):                                         # no receipt after h2; the other jobs keep reporting
        sim.now = now = sim.now + 3600
        for job in mod.PERIOD_GRACE_S:
            if job != "upkeep":
                os.utime(rd / f"{job}.json", (now, now))
        rc, o = _run_watch(mod, capsys)
        if rc:
            out.append((h, o))
    assert [h for h, _ in out] == [31, 33], out
    assert "no clean round closed in 30 h" in out[0][1] and "cron job upkeep: last result (fail) is older than 30 h" \
        in out[1][1], out


def test_upkeep_job_writes_the_watch_copy_of_its_last_clean_round(tmp_path, watch, monkeypatch, capsys):
    """The real script into a receipts dir, then the watch: a clean round moves upkeep.closed-at; a failed round
    leaves it; 31 h after the last clean round the watch pages once, naming the failed phase."""
    mod, _, rd = watch
    rd.mkdir()
    clean = _rec(age_h=32)
    r, _ = _upkeep(tmp_path / "a", _not_due(clean), receipts=rd)
    assert (rd / "upkeep.closed-at").read_text().strip() == _z(clean["at"]) and r.returncode == 1, r.stdout
    failed = {**_rec(age_h=1, steps=_fail("extract", code="boom")), "status": "partial"}
    r, _ = _upkeep(tmp_path / "a", _ran(failed, 1), gbrain_rc=1, receipts=rd)
    assert (rd / "upkeep.closed-at").read_text().strip() == _z(clean["at"]), r.stdout     # not clean: unchanged
    (rd / "ARMED-AT").write_text("")
    for job in mod.PERIOD_GRACE_S:
        (rd / f"{job}.json").write_text(json.dumps({"result": "ok"}))
    (rd / "upkeep.json").write_text(json.dumps({"job": "upkeep", "result": "fail", "rc": r.returncode, "ended": "e",
                                                "effect": _effect(r.stdout), "tail": r.stdout.splitlines()[-3:]}))
    rc, out = _run_watch(mod, capsys)
    assert rc == 1 and out.rstrip().endswith("failed in the last round: extract") and "boom" not in out, out
    assert _run_watch(mod, capsys) == (0, "")


def test_daily_job_failure_still_pages_per_run(watch, capsys):
    """Only upkeep's failed ticks are not pages: a daily job's failed run pages with its tail, per run."""
    mod, _, rd = watch
    rd.mkdir()
    (rd / "ARMED-AT").write_text("")
    for job in mod.PERIOD_GRACE_S:
        (rd / f"{job}.json").write_text(json.dumps({"result": "ok"}))
    (rd / "upkeep.closed-at").write_text(_z(_iso(1)) + "\n")
    for ended in ("e1", "e2"):
        (rd / "nightly-sync.json").write_text(json.dumps({"result": "fail", "rc": 1, "ended": ended, "tail": ["boom"]}))
        rc, out = _run_watch(mod, capsys)
        assert rc == 1 and f"cron job nightly-sync fail rc=1 at {ended}: boom" in out, out


# ---- the run always grades itself; the dispatcher's own failures carry no page key ----------------------------------
def _job_env_real_upkeep(tmp_path, cfg):
    """gbrainjob running the REAL jobs/upkeep.sh against the fake gbrain + psql (cfg as _fake_bin's)."""
    b = _fake_bin(tmp_path / "bin", cfg)
    (tmp_path / "run.py").write_text(RUN_GBRAINJOB)
    env = {**os.environ, "GBRAIN_STATE_DIR": str(tmp_path / "state"), "GBRAIN_JOBS_DIR": str(STACK / "cron" / "jobs"),
           "PATH": f"{b}:{os.environ['PATH']}", "GBRAIN_BIN": str(b / "gbrain"), "GBRAIN_PSQL": str(b / "psql"),
           "GBRAIN_UPKEEP_GRADE_S": "4", "GBRAIN_UPKEEP_MIN_S": "1", "GBRAIN_UPKEEP_SQL_TIMEOUT_S": "1",
           "GBRAIN_UPKEEP_SET_TIMEOUT_S": "1", "GBRAIN_UPKEEP_STATUS_TIMEOUT_S": "2"}       # preflight <= 10 s
    for k in ("GBRAIN_RECEIPTS_DIR", "GBRAINJOB_BRAIN_LOCK_BUSY", "GBRAIN_UPKEEP_EMBED_DAILY_USD", "GBRAIN_UPKEEP_STALE_H",
              "GBRAIN_UPKEEP_TRANSCRIPTS_ARCHIVE", "GBRAIN_UPKEEP_OWN_SOURCE"):
        env.pop(k, None)
    return env


def _run_job(tmp_path, env, job, timeout, wait=0):
    p = subprocess.run([sys.executable, str(tmp_path / "run.py"), str(STACK / "cron" / "gbrainjob"), job, str(wait),
                        str(timeout)], env=env, capture_output=True, text=True, timeout=120)
    return p, json.loads((tmp_path / "state" / "results" / f"{job}.json").read_text())


def test_upkeep_that_outlasts_its_budget_ends_itself_and_grades(tmp_path):
    """maintain gets the time gbrainjob left minus GRADE_S, then a TERM; the tick prints an EFFECT and exits by the
    clean-round rule; the dispatcher's kill never fires."""
    for sub, persisted, want in (("fresh", _rec(age_h=2), 0), ("stale", _rec(age_h=43), 1)):
        t = tmp_path / sub
        env = _job_env_real_upkeep(t, {"outcome": _ran(_rec()), "sleep": 60, "status": _upkeep_status(persisted),
                                       "persisted": persisted, "archive": "false"})
        t0 = time.monotonic()
        p, rec = _run_job(t, env, "upkeep", timeout=20)
        took = time.monotonic() - t0
        assert rec["rc"] == want and rec["effect"]["status"] == "out_of_time", (p.stdout, rec)
        assert rec["effect"]["code"] == "budget_exhausted" and "killed" not in " ".join(rec["tail"]), rec
        assert took < 20 and rec["secs"] < 20, (took, rec)              # ended itself, inside the job timeout
        assert "faults" not in rec["effect"]


def test_a_hung_status_call_ends_graded_not_killed(tmp_path):
    """A `maintain --status` that hangs is cut at its own timeout; the tick grades and writes its own receipt."""
    rec = _rec()
    env = _job_env_real_upkeep(tmp_path, {"outcome": _ran(rec), "status": _upkeep_status(rec), "persisted": rec,
                                          "status_sleep": 60, "archive": "false"})
    t0 = time.monotonic()
    p, receipt = _run_job(tmp_path, env, "upkeep", 30)
    assert time.monotonic() - t0 < 30, receipt
    assert "killed" not in json.dumps(receipt), (p.stdout, receipt)
    assert (receipt["effect"]["status"], receipt["effect"]["code"]) == ("refused", "embed_cap_unchecked"), receipt


def test_dispatcher_failures_carry_no_page_key(tmp_path):
    """Item 1: the per-fault keys are deleted. The backstop kill (a failure whatever the child exits with) and the
    database unreachable for either lock write a plain failed receipt; the watch does not page an upkeep receipt."""
    env = _job_env(tmp_path / "kill")
    (tmp_path / "kill" / "run.py").write_text(RUN_GBRAINJOB.replace("g.TERM_GRACE_S = 0", "g.TERM_GRACE_S = 1"))
    (tmp_path / "kill" / "jobs" / "upkeep.sh").write_text("#!/bin/bash\ntrap 'exit 0' TERM\nwhile :; do sleep 0.2; done\n")
    p, rec = _run_job(tmp_path / "kill", env, "upkeep", 2)
    assert (rec["result"], rec["rc"], rec["effect"]) == ("fail", 124, {}), (p.stdout, rec)
    assert "killed at its 2 s timeout" in rec["tail"][-1], rec
    for sub, down in (("job", "job:upkeep"), ("brain", f"lock:{gbrainjob.BRAIN_LOCK}")):
        env = _job_env(tmp_path / sub)
        _fake_bin(tmp_path / sub / "bin", {"down_keys": [gbrainjob.lock_key(down)]})
        p, rec = _run_job(tmp_path / sub, {**env, "JOB": "upkeep", "SLEEP": "0"}, "upkeep", timeout=30)
        assert (rec["result"], rec["effect"]) == ("fail", {}) and "database unreachable" in rec["tail"][0], (sub, rec)
    src = (STACK / "cron" / "gbrainjob").read_text() + (STACK / "gbrain-stack-watch").read_text()
    assert "fault_keys" not in src and '"faults"' not in src and "faults" not in (STACK / "cron" / "jobs" /
                                                                                  "upkeep.sh").read_text()


def test_watch_ages_out_a_failed_receipt_too(watch, capsys):
    """No receipt for period + grace pages whatever the last one said (a job that stops after a failure)."""
    mod, _, rd = watch
    rd.mkdir()
    (rd / "ARMED-AT").write_text("")
    for job in mod.PERIOD_GRACE_S:
        (rd / f"{job}.json").write_text(json.dumps({"result": "ok"}))
    (rd / "upkeep.closed-at").write_text(_z(_iso(1)) + "\n")
    p = rd / "upkeep.json"
    p.write_text(json.dumps({"job": "upkeep", "result": "fail", "rc": 1, "ended": "x", "effect": {}, "tail": []}))
    assert _run_watch(mod, capsys) == (0, "")                                    # fresh and failed: no page
    old = time.time() - mod.PERIOD_GRACE_S["upkeep"] - 60
    os.utime(p, (old, old))
    rc, out = _run_watch(mod, capsys)
    assert rc == 1 and "cron job upkeep: last result (fail) is older than 30 h" in out, out


def test_preflight_and_grading_fit_inside_the_job_timeout():
    """Every call outside the round has its own timeout; their sum plus the grading reserve fits the job's timeout."""
    src = (STACK / "cron" / "jobs" / "upkeep.sh").read_text()
    val = {k: int(re.search(rf'{k}="\$\{{GBRAIN_UPKEEP_\w+:-(\d+)\}}"', src).group(1))
           for k in ("SQL_S", "STATUS_S", "SET_S", "GRADE_S", "MIN_S", "DUE_WAIT_S")}
    assert "PREFLIGHT_S=$(( 4 * SQL_S + 2 * SET_S + 2 * STATUS_S ))" in src
    preflight = 4 * val["SQL_S"] + 2 * val["SET_S"] + 2 * val["STATUS_S"]
    assert val["GRADE_S"] >= 60 + val["SQL_S"]                                  # kill grace + the grader's one call
    assert preflight + val["GRADE_S"] + val["MIN_S"] < gbrainjob.JOBS["upkeep"]["timeout"]
    assert preflight + val["DUE_WAIT_S"] + val["GRADE_S"] + val["MIN_S"] < gbrainjob.JOBS["upkeep"]["timeout"]   # t_18c22441
    body = src.split("<<'PY'")[0]
    for call in re.findall(r'^\s*(?:\w+=\$\()?"\$(?:PSQL|GBRAIN_BIN)"[^\n]*', body, re.M):   # bare calls outside the round
        assert "maintain --unattended" in call, call


# ---- the rehearsal (item 3): deploy/stack/tools/upkeep-rehearsal against a five-page fixture --------------------------
REHEARSAL_FIXTURE = """create table pages (id serial primary key, slug text not null, compiled_truth text, timeline text);
create table config (key text primary key, value text);
create table links (id serial primary key, from_id int, to_id int);
insert into pages (slug, compiled_truth, timeline) values ('a', 'alpha', ''), ('b', 'beta', ''), ('c', 'gamma', ''),
  ('d', 'delta', ''), ('e', 'SYNTHETIC_PAGE_TEXT', '');
insert into config values ('maintenance.last_run', '{"at":"2026-12-01T00:00:00.000Z","cursor":null,"next_due_at":"2099-01-01T00:00:00.000Z"}');
"""
# One stand-in "round": rewrites page a, adds a link, writes one config key and calls the embedder stand-in once.
REHEARSAL_ROUND = """export PGPASSWORD="$(cat /tmp/upkeep-rehearsal/secrets/pg-password)"
psql -h "$PGHOST" -U gbrain -d gbrain -Xq -c "update pages set compiled_truth = compiled_truth || 'x' where slug = 'a';
  insert into links (from_id, to_id) values (1, 2); insert into config values ('k.' || (select count(*) from links), 'v')" >/dev/null
wget -q -O /dev/null --post-data '{"input":["x"]}' "$STANDIN_URL/v1/embeddings"
echo 'EFFECT {"status": "ran", "phases_failed": ["extract"], "free": "SYNTHETIC_PAGE_TEXT"}'
"""


@pytest.mark.skipif(shutil.which("docker") is None, reason="docker not installed")
def test_upkeep_rehearsal_measures_a_five_page_fixture(tmp_path):
    dump = tmp_path / "fixture.sql"
    dump.write_text(REHEARSAL_FIXTURE)
    name = f"t-upkeep-rehearsal-{os.getpid()}"
    r = subprocess.run([sys.executable, str(STACK / "tools" / "upkeep-rehearsal"), "--dump", str(dump),
                        "--image", "postgres:16-alpine", "--pg-image", "postgres:16-alpine", "--standin-image",
                        "python:3.13-slim", "--rounds", "2", "--name", name, "--round-cmd", REHEARSAL_ROUND],
                       capture_output=True, text=True, timeout=600)
    if r.returncode != 0 and "Cannot connect to the Docker daemon" in r.stderr + r.stdout:
        pytest.skip("docker daemon not reachable")
    assert r.returncode == 0, r.stdout + r.stderr
    lines = [json.loads(x) for x in r.stdout.splitlines()]
    assert lines[0] == {"restored_tables": 3, "pages": 5, "restore_errors": 0}
    for i, row in enumerate(lines[1:], 1):
        assert (row["round"], row["forced_due"], row["rc"]) == (i, i > 1, 0), row
        assert row["tables"] == {"config": 1, "links": 1} and row["config_added"] == [f"k.{i}"], row
        assert (row["pages_body_changed"], row["pages_added"], row["pages_removed"], row["standin_calls"]) == (1, 0, 0, 1)
        assert row["effect"] == {"status": "ran", "phases_failed": ["extract"]}, row       # listed EFFECT keys only
        assert isinstance(row["secs"], float)
    assert "SYNTHETIC_PAGE_TEXT" not in r.stdout                                  # no page text, no free text
    left = subprocess.run(["docker", "ps", "-a", "--filter", f"name={name}", "--format", "{{.Names}}"],
                          capture_output=True, text=True).stdout
    assert left.strip() == "", left                                               # every scratch container removed
