#!/usr/bin/env python3

import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest


TOOLS = Path(__file__).resolve().parents[1] / "linux"


@unittest.skipUnless(sys.platform == "linux", "requires Linux signals and process groups")
class PortableWebTests(unittest.TestCase):
    def test_interrupt_and_readiness(self):
        # The readiness line must disable the timeout. TERM must reach a child
        # in a separate session even when Ctrl+C is sent only to the launcher.
        command = (
            "trap 'exit 0' TERM; printf 'dsh web: http://127.0.0.1:3081/\\n'; "
            "while true; do sleep 0.1; done"
        )
        env = {**os.environ, "DSH_PORTABLE_START_TIMEOUT": "1"}
        with subprocess.Popen(
            [sys.executable, TOOLS / "portable-web.py", "/bin/bash", "-c", command],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
        ) as proc:
            try:
                time.sleep(1.5)
                self.assertIsNone(proc.poll())
                proc.send_signal(signal.SIGINT)
                stdout, stderr = proc.communicate(timeout=6)
                self.assertEqual(proc.returncode, 130, stderr)
                self.assertIn("dsh web: http://127.0.0.1:3081/", stdout)
                self.assertIn("Stopping DSH", stderr)
            finally:
                if proc.poll() is None:
                    proc.terminate()
                    proc.wait(timeout=6)

    def test_startup_timeout_returns(self):
        env = {**os.environ, "DSH_PORTABLE_START_TIMEOUT": "1"}
        result = subprocess.run(
            [sys.executable, TOOLS / "portable-web.py", "/bin/sleep", "60"],
            capture_output=True, text=True, env=env, timeout=7,
        )
        self.assertEqual(result.returncode, 124, result.stderr)
        self.assertIn("did not become ready within 1 seconds", result.stderr)

    def test_insecure_credentials_fail_before_start(self):
        with tempfile.TemporaryDirectory() as home:
            credentials = Path(home) / '.credentials.yaml'
            credentials.touch()
            credentials.chmod(0o644)
            env = {**os.environ, 'DSH_HOME': home}
            result = subprocess.run(
                [sys.executable, TOOLS / 'portable-web.py', '--check-storage'],
                capture_output=True, text=True, env=env, timeout=5,
            )
            self.assertEqual(result.returncode, 1)
            self.assertIn('mode 0644', result.stderr)

    def test_menu_and_wsl_default_port(self):
        with tempfile.TemporaryDirectory(prefix="dsh-portable-web-test-") as directory:
            root = Path(directory)
            tools = root / "portable-tools/linux"
            tools.mkdir(parents=True)
            (root / 'data').mkdir()
            for name in ("portable.sh", "portable-common.sh", "portable-menu.sh", "portable-web.py"):
                shutil.copyfile(TOOLS / name, tools / name)
            (tools.parent / ".dsh-portable-linux-managed").touch()
            runtime = root / "runtime/node/bin"
            runtime.mkdir(parents=True)
            commands = root / "node_modules/.bin"
            commands.mkdir(parents=True)
            for name in (runtime / "node", commands / "pnpm", commands / "dsh", commands / "uname"):
                data = "#!/bin/bash\n"
                if name.name == "dsh":
                    data += "printf '[ARG] %s\\n' \"$@\"\n"
                if name.name == "uname":
                    data += "printf '%s\\n' linux-microsoft-WSL2\n"
                name.write_text(data, encoding="utf-8")
                name.chmod(0o755)
            env = {**os.environ, "PATH": f"{commands}:{os.environ['PATH']}"}

            def launch(*args, input=None):
                return subprocess.run(
                    ["bash", tools / "portable.sh", *args], input=input, capture_output=True,
                    text=True, env=env, check=True, timeout=6,
                ).stdout

            expected = "[ARG] web\n[ARG] --no-open\n[ARG] --port\n[ARG] 0\n"
            self.assertEqual(launch("start"), expected)
            self.assertEqual(launch("start", "--port", "3081"), expected.replace("[ARG] 0", "[ARG] 3081"))
            menu = launch("menu", input="1\n\n0\n")
            self.assertIn("1. Start DSH Web", menu)
            self.assertIn(expected, menu)
            self.assertGreaterEqual(menu.count("DeepSeek Harness Portable"), 2)

            # Even if the supervisor disappears, its live child must prevent
            # a second Web instance from opening the same installation data.
            fake_dsh = commands / 'dsh'
            original = fake_dsh.read_text(encoding='utf-8')
            fake_dsh.write_text('#!/bin/bash\nprintf "%s\\n" "$$"\nexec sleep 60\n', encoding='utf-8')
            command = ['bash', tools / 'portable.sh', 'start']
            child = None
            with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env) as supervisor:
                try:
                    self.assertTrue(select.select([supervisor.stdout], [], [], 5)[0])
                    child = int(supervisor.stdout.readline())
                    supervisor.kill()
                    supervisor.wait(timeout=5)
                    duplicate = subprocess.run(command, capture_output=True, text=True, env=env, timeout=5)
                    self.assertEqual(duplicate.returncode, 1)
                    self.assertIn('DSH Web is already running or stopping', duplicate.stderr)
                finally:
                    if child is not None:
                        try:
                            os.kill(child, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                    if supervisor.poll() is None:
                        supervisor.terminate()
                        supervisor.wait(timeout=6)
                    fake_dsh.write_text(original, encoding='utf-8')
            for _ in range(50):
                retry = subprocess.run(command, capture_output=True, text=True, env=env, timeout=5)
                if retry.returncode == 0:
                    break
                time.sleep(0.02)
            self.assertEqual(retry.stdout, expected)


if __name__ == "__main__":
    unittest.main()
