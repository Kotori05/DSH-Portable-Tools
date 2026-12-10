#!/usr/bin/env python3
"""Supervise the foreground Portable Web command on Linux and WSL."""

import os
from pathlib import Path
import re
import selectors
import signal
import stat
import sys
import tempfile
import time


ADVERTISED_URL = re.compile(rb"^dsh web: https?://\S+\s*$")
PROGRESS_INTERVAL = 15
STOP_GRACE = 4


def status(message):
    print(f"[Web] {message}", file=sys.stderr, flush=True)


def on_wsl_windows_drive():
    return bool(re.match(r"^/mnt/[a-z]/", os.getcwd()) and "microsoft" in os.uname().release.lower())


def startup_timeout():
    setting = os.environ.get("DSH_PORTABLE_START_TIMEOUT", "240" if on_wsl_windows_drive() else "120")
    if not setting.isascii() or not setting.isdecimal() or len(setting) > 5 or int(setting) > 86400:
        raise ValueError("DSH_PORTABLE_START_TIMEOUT must be 0–86400 seconds.")
    return int(setting)


def check_credentials_storage():
    home = os.environ.get("DSH_HOME")
    if not home:
        return
    directory = Path(home)
    # Portable installations lay out data/ at install time. Check the mode of
    # a private file because DrvFS without metadata may ignore the mode argument.
    with tempfile.TemporaryFile(dir=directory) as probe:
        supports_private_files = not (stat.S_IMODE(os.fstat(probe.fileno()).st_mode) & 0o077)
    if not supports_private_files:
        raise ValueError(
            f"{directory} cannot store owner-only credentials (0600). "
            "On WSL, deploy to the Linux filesystem under $HOME and start that installation."
        )
    credentials = directory / ".credentials.yaml"
    try:
        mode = stat.S_IMODE(credentials.stat().st_mode)
    except FileNotFoundError:
        return
    if mode & 0o077:
        raise ValueError(f"{credentials} has mode {mode:04o}. Set it to owner-only (chmod 600) before starting.")


def launch(command):
    read_fd, write_fd = os.pipe()
    # Keep the supervisor responsive even if the child's exec or startup I/O
    # blocks on a Windows-mounted drive. Popen waits for exec to finish.
    pid = os.fork()
    if pid == 0:
        try:
            os.setsid()
            for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGPIPE):
                signal.signal(sig, signal.SIG_DFL)
            os.close(read_fd)
            os.dup2(write_fd, sys.stdout.fileno())
            os.close(write_fd)
            with open(os.devnull, "rb") as stdin:
                os.dup2(stdin.fileno(), sys.stdin.fileno())
            os.execv(command[0], command)
        except (OSError, ValueError) as error:
            status(f"Could not start DSH: {error}")
        os._exit(127)
    os.close(write_fd)
    return pid, read_fd


def signal_child(pid, sig):
    try:
        os.killpg(pid, sig)
    except ProcessLookupError:
        # The child might have been interrupted before it entered its session.
        try:
            os.kill(pid, sig)
        except ProcessLookupError:
            pass


def supervise(command, timeout):
    interrupted = None

    def interrupt(sig, _frame):
        nonlocal interrupted
        interrupted = sig

    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, interrupt)

    if on_wsl_windows_drive():
        status("This installation is on a Windows drive. Startup can be slower over WSL's Windows mount.")
    status("Starting DSH. The browser URL will appear when the application is ready. Press Ctrl+C to stop.")
    pid, output = launch(command)
    start = time.monotonic()
    next_progress = start + PROGRESS_INTERVAL
    deadline = start + timeout if timeout else None
    ready = False
    pending = b""
    stopping = None
    force_at = None
    with selectors.DefaultSelector() as selector:
        selector.register(output, selectors.EVENT_READ)
        try:
            while True:
                now = time.monotonic()
                if stopping is None and interrupted is not None:
                    stopping = 128 + interrupted
                    status("Stopping DSH…")
                elif stopping is None and not ready and deadline is not None and now >= deadline:
                    stopping = 124
                    status(f"DSH did not become ready within {timeout} seconds. See the output above for startup errors.")
                if stopping is not None and force_at is None:
                    signal_child(pid, signal.SIGTERM)
                    force_at = now + STOP_GRACE
                elif stopping is not None and now >= force_at:
                    signal_child(pid, signal.SIGKILL)
                    if os.waitpid(pid, os.WNOHANG)[0] == 0:
                        status(f"Stop sent to DSH process {pid}. Kernel I/O is delaying its exit. This installation cannot start another Web instance until it exits.")
                    return stopping
                elif not ready and now >= next_progress:
                    status(f"Still waiting for startup ({int(now - start)} seconds).")
                    next_progress = now + PROGRESS_INTERVAL

                for key, _mask in selector.select(0.2):
                    chunk = os.read(key.fd, 16384)
                    if not chunk:
                        selector.unregister(key.fd)
                        continue
                    try:
                        sys.stdout.buffer.write(chunk)
                        sys.stdout.buffer.flush()
                    except BrokenPipeError:
                        stopping = 141
                    if not ready:
                        *lines, pending = (pending + chunk).split(b"\n")
                        ready = any(ADVERTISED_URL.fullmatch(line) for line in lines)
                        pending = pending[-8192:]

                exited, result = os.waitpid(pid, os.WNOHANG)
                if exited:
                    # A short-lived command such as `start --help` may exit
                    # with stdout still buffered in the pipe.
                    while selector.select(0):
                        chunk = os.read(output, 16384)
                        if not chunk:
                            break
                        try:
                            sys.stdout.buffer.write(chunk)
                            sys.stdout.buffer.flush()
                        except BrokenPipeError:
                            stopping = 141
                            break
                    if stopping is not None:
                        return stopping
                    code = os.waitstatus_to_exitcode(result)
                    return code if code >= 0 else 128 - code
        finally:
            os.close(output)


if __name__ == "__main__":
    try:
        check_credentials_storage()
        if sys.argv[1:] == ["--check-storage"]:
            sys.exit(0)
        if len(sys.argv) < 2:
            raise ValueError("An absolute path to the DSH launcher is required.")
        sys.exit(supervise(sys.argv[1:], startup_timeout()))
    except (OSError, ValueError) as exc:
        status(str(exc))
        sys.exit(1)
