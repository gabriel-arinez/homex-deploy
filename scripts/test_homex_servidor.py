#!/usr/bin/python3
"""Pruebas de comportamiento de homex-servidor.sh y backup_and_offsite.sh."""
from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]

DOCKER_MOCK = """#!/usr/bin/python3
import os, sys

events = os.environ["TEST_EVENTS"]
args = sys.argv[1:]
with open(events, "a", encoding="utf-8") as fh:
    fh.write("docker " + " ".join(args) + "\\n")

fail = os.environ.get("TEST_FAIL", "")
if args[:1] == ["info"]:
    sys.exit(1 if fail == "docker_info" else 0)

if args[:1] == ["compose"]:
    if "config" in args and "--quiet" in args:
        sys.exit(1 if fail == "compose_config" else 0)
    if "ps" in args and "--status" in args:
        if fail == "compose_ps":
            sys.exit(1)
        if os.environ.get("TEST_PG_RUNNING", "1") == "1":
            print("postgres\\napi\\nworker")
        else:
            print("")
        sys.exit(0)
    if "exec" in args and "psql" in " ".join(args):
        sys.exit(0)
    sys.exit(0)

if args[:1] == ["inspect"]:
    fmt = args[2] if len(args) > 2 else ""
    if "State.Health" in fmt:
        print("healthy")
    elif "State.Running" in fmt:
        target = args[-1]
        if target.endswith("-postgres-1") and os.environ.get("TEST_PG_RUNNING", "1") == "0":
            print("false")
        else:
            print("true")
    sys.exit(0)

if args[:1] == ["exec"]:
    cmd = " ".join(args)
    if "redis-cli" in cmd:
        if fail == "redis":
            print("Could not connect to Redis", file=sys.stderr)
            sys.exit(1)
        print(os.environ.get("TEST_REDIS_LLEN", "0"))
        sys.exit(0)
    if "celery" in cmd and "inspect" in cmd:
        kind = args[-1]
        if fail == "celery_active" and kind == "active":
            print('{"worker@homex-worker": [{"id": "task-1"}]}')
        elif fail == "celery_reserved" and kind == "reserved":
            print('{"worker@homex-worker": [{"id": "task-2"}]}')
        elif fail == "celery_scheduled" and kind == "scheduled":
            print('{"worker@homex-worker": [{"id": "task-3"}]}')
        elif fail == "celery_err":
            sys.exit(1)
        else:
            print('{"worker@homex-worker": []}')
        sys.exit(0)
    sys.exit(0)
"""

SYSTEMCTL_MOCK = """#!/usr/bin/python3
import os, sys

events = os.environ["TEST_EVENTS"]
state_file = os.environ["TEST_CF_STATE"]
args = sys.argv[1:]
with open(events, "a", encoding="utf-8") as fh:
    fh.write("systemctl " + " ".join(args) + "\\n")

fail = os.environ.get("TEST_FAIL", "")
action = args[0] if args else ""
if action == "is-active":
    st = open(state_file, encoding="utf-8").read().strip()
    print(st)
    sys.exit(0 if st == "active" else 3)
if action == "start":
    if fail == "cf_start":
        sys.exit(1)
    open(state_file, "w", encoding="utf-8").write("active\\n")
    sys.exit(0)
if action == "stop":
    if fail == "cf_stop":
        sys.exit(1)
    open(state_file, "w", encoding="utf-8").write("inactive\\n")
    sys.exit(0)
sys.exit(0)
"""

SUDO_MOCK = """#!/usr/bin/python3
import os, subprocess, sys

events = os.environ["TEST_EVENTS"]
args = sys.argv[1:]
with open(events, "a", encoding="utf-8") as fh:
    fh.write("sudo " + " ".join(args) + "\\n")
if args[:1] == ["-n"]:
    sys.exit(0 if os.environ.get("TEST_SUDO_OK", "1") == "1" else 1)
sys.exit(subprocess.call(args))
"""

CURL_MOCK = """#!/usr/bin/python3
import os, sys

with open(os.environ["TEST_EVENTS"], "a", encoding="utf-8") as fh:
    fh.write("curl " + " ".join(sys.argv[1:]) + "\\n")
sys.exit(1 if os.environ.get("TEST_FAIL") == "https" else 0)
"""

PYTHON3_MOCK = """#!/usr/bin/python3
import json, os, sys

if len(sys.argv) > 1 and sys.argv[1] == "-c":
    code = sys.argv[2]
    data = json.loads(sys.argv[3])
    total = sum(len(v) for v in data.values() if isinstance(v, list))
    print(total)
    sys.exit(0)
with open(os.environ["TEST_EVENTS"], "a", encoding="utf-8") as fh:
    fh.write("python3 " + " ".join(sys.argv[1:]) + "\\n")
sys.exit(0)
"""

SMOKE_MOCK = """#!/bin/sh
printf 'smoke HOMEX_SMOKE_HTTP=%s\\n' "${HOMEX_SMOKE_HTTP:-unset}" >> "$TEST_EVENTS"
exit 0
"""

BACKUP_MOCK = """#!/bin/sh
printf 'backup.sh\\n' >> "$TEST_EVENTS"
[ "${TEST_FAIL:-}" = "backup" ] && exit 19
echo "/tmp/homex-20261128T000000Z"
echo "homex-backup-ok"
"""


class HomexServidorTests(unittest.TestCase):
    def make_env(self, root: Path, cf_initial: str = "inactive", **extra: str) -> dict[str, str]:
        (root / "bin").mkdir(exist_ok=True)
        (root / "scripts").mkdir(exist_ok=True)
        (root / "backups").mkdir(exist_ok=True)
        for name in ("docker-compose.yml", "compose.production.yml", "compose.manual-demo.yml"):
            shutil.copyfile(ROOT / name, root / name)
        (root / ".env.production").write_text("COMPOSE_PROJECT_NAME=homex-prod\n", encoding="utf-8")
        (root / ".env.manual-demo").write_text("COMPOSE_PROJECT_NAME=homex-manual-demo\n", encoding="utf-8")
        shutil.copyfile(ROOT / "scripts/homex-servidor.sh", root / "scripts/homex-servidor.sh")
        (root / "scripts/homex-servidor.sh").chmod(0o700)
        shutil.copyfile(ROOT / "scripts/backup_and_offsite.sh", root / "scripts/backup_and_offsite.sh")
        (root / "scripts/backup_and_offsite.sh").chmod(0o700)

        for rel, content in {
            "bin/docker": DOCKER_MOCK,
            "bin/systemctl": SYSTEMCTL_MOCK,
            "bin/sudo": SUDO_MOCK,
            "bin/curl": CURL_MOCK,
            "bin/python3": PYTHON3_MOCK,
            "scripts/smoke.sh": SMOKE_MOCK,
            "scripts/backup.sh": BACKUP_MOCK,
        }.items():
            p = root / rel
            p.write_text(content, encoding="utf-8")
            p.chmod(0o700)

        events = root / "events.txt"
        events.touch()
        cf_state = root / "cf_state.txt"
        cf_state.write_text(cf_initial + "\n", encoding="utf-8")
        env = dict(os.environ)
        env.update(
            PATH=f"{root / 'bin'}:{os.environ['PATH']}",
            HOMEX_DEPLOY_DIR=str(root),
            HOMEX_PROD_ENV=str(root / ".env.production"),
            HOMEX_DEMO_ENV=str(root / ".env.manual-demo"),
            HOMEX_BACKUP_LOCK=str(root / "backups/.backup.lock"),
            HOMEX_OPS_LOCK=str(root / "backups/.homex-ops.lock"),
            HOMEX_DRAIN_ATTEMPTS="2",
            HOMEX_DRAIN_SLEEP="0",
            HOMEX_NONINTERACTIVE="1",
            TEST_EVENTS=str(events),
            TEST_CF_STATE=str(cf_state),
        )
        env.update(extra)
        return env

    def run_srv(self, root: Path, env: dict[str, str], *args: str) -> tuple[subprocess.CompletedProcess, list[str]]:
        res = subprocess.run(
            ["bash", str(root / "scripts/homex-servidor.sh"), *args],
            cwd=root,
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )
        lines = (root / "events.txt").read_text(encoding="utf-8").splitlines()
        return res, lines

    def test_iniciar_separates_internal_smoke_cloudflared_and_https(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = self.make_env(root, cf_initial="inactive")
            res, events = self.run_srv(root, env, "iniciar")
            self.assertEqual(res.returncode, 0, res.stderr)
            idx_smoke = next(i for i, e in enumerate(events) if "smoke HOMEX_SMOKE_HTTP=0" in e)
            idx_cf = next(i for i, e in enumerate(events) if "systemctl start homex-cloudflared.service" in e)
            idx_curl = next(i for i, e in enumerate(events) if e.startswith("curl "))
            self.assertLess(idx_smoke, idx_cf)
            self.assertLess(idx_cf, idx_curl)

    def test_iniciar_fails_when_cloudflared_start_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = self.make_env(root, cf_initial="inactive", TEST_FAIL="cf_start")
            res, _ = self.run_srv(root, env, "iniciar")
            self.assertNotEqual(res.returncode, 0)

    def test_detener_fails_when_cloudflared_stop_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = self.make_env(root, cf_initial="active", TEST_FAIL="cf_stop")
            res, events = self.run_srv(root, env, "detener")
            self.assertNotEqual(res.returncode, 0)
            self.assertFalse(any("stop worker" in e for e in events))

    def test_detener_aborts_on_redis_error_and_does_not_stop_worker(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = self.make_env(root, cf_initial="active", TEST_FAIL="redis")
            res, events = self.run_srv(root, env, "detener")
            self.assertNotEqual(res.returncode, 0)
            self.assertTrue(any("stop frontend-proxy api beat" in e for e in events))
            self.assertFalse(any("stop worker" in e for e in events))

    def test_detener_aborts_when_celery_tasks_remain_active(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = self.make_env(root, cf_initial="active", TEST_FAIL="celery_active")
            res, events = self.run_srv(root, env, "detener")
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("Parada cancelada de forma segura", res.stderr)
            self.assertFalse(any("stop worker" in e for e in events))

    def test_cold_backup_stops_temp_postgres_on_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = self.make_env(root, TEST_PG_RUNNING="0", TEST_FAIL="backup")
            res, events = self.run_srv(root, env, "respaldar")
            self.assertNotEqual(res.returncode, 0)
            self.assertTrue(any("up -d --no-deps postgres" in e for e in events))
            self.assertTrue(any("stop postgres" in e for e in events))

    def test_scheduled_backup_distinguishes_stopped_from_docker_error(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env_stopped = self.make_env(root, HOMEX_BACKUP_SKIP_IF_STOPPED="1", TEST_PG_RUNNING="0")
            res_ok = subprocess.run(
                ["sh", "scripts/backup_and_offsite.sh"],
                cwd=root, env=env_stopped, capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(res_ok.returncode, 0, res_ok.stderr)
            self.assertIn("homex-backup-skipped-prod-stopped", res_ok.stdout)

            env_err = self.make_env(root, HOMEX_BACKUP_SKIP_IF_STOPPED="1", TEST_FAIL="docker_info")
            res_err = subprocess.run(
                ["sh", "scripts/backup_and_offsite.sh"],
                cwd=root, env=env_err, capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(res_err.returncode, 0)

            env_ps_err = self.make_env(root, HOMEX_BACKUP_SKIP_IF_STOPPED="1", TEST_FAIL="compose_ps")
            res_ps_err = subprocess.run(
                ["sh", "scripts/backup_and_offsite.sh"],
                cwd=root, env=env_ps_err, capture_output=True, text=True, timeout=10,
            )
            self.assertNotEqual(res_ps_err.returncode, 0)

    def test_celery_queries_active_reserved_scheduled_separately(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = self.make_env(root, cf_initial="active", TEST_FAIL="celery_reserved")
            res, events = self.run_srv(root, env, "detener")
            self.assertNotEqual(res.returncode, 0)
            self.assertTrue(any("inspect --json active" in e for e in events))
            self.assertTrue(any("inspect --json reserved" in e for e in events))
            self.assertTrue(any("inspect --json scheduled" in e for e in events))
            self.assertFalse(any("stop worker" in e for e in events))

    def test_menu_cold_backup_stops_pg_and_releases_lock_immediately(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = self.make_env(root, TEST_PG_RUNNING="0")
            res = subprocess.run(
                ["bash", str(root / "scripts/homex-servidor.sh")],
                input="9\n11\n0\n",
                cwd=root,
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            events = (root / "events.txt").read_text(encoding="utf-8").splitlines()
            self.assertTrue(any("up -d --no-deps postgres" in e for e in events))
            self.assertTrue(any("stop postgres" in e for e in events))
            # Lock must be released right after option 9 finishes (before menu exits)
            res2, _ = self.run_srv(root, env, "iniciar")
            self.assertEqual(res2.returncode, 0, res2.stderr)

    def test_ops_lock_coordinates_with_backup_and_offsite(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = self.make_env(root, HOMEX_BACKUP_SKIP_IF_STOPPED="1", TEST_PG_RUNNING="0")
            # Simulate external systemd backup holding OPS_LOCK
            import fcntl
            lock_path = root / "backups/.homex-ops.lock"
            with open(lock_path, "w") as lf:
                fcntl.flock(lf, fcntl.LOCK_EX | fcntl.LOCK_NB)
                res, _ = self.run_srv(root, env, "iniciar")
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("otra operación administrativa", res.stderr)
                res_b = subprocess.run(
                    ["sh", "scripts/backup_and_offsite.sh"],
                    cwd=root, env=env, capture_output=True, text=True, timeout=10,
                )
                self.assertNotEqual(res_b.returncode, 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
