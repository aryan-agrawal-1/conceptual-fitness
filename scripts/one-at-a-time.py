#!/usr/bin/env python3
import fcntl
import os
import signal
import subprocess
import sys
from contextlib import suppress
from pathlib import Path


QUEUED = "HEAVY_WORK_QUEUED"
LOW_PRIORITY = 10


def lock_path():
    shared_git_folder = subprocess.run(
        ["git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
        cwd=Path(__file__).parent, check=True, capture_output=True, text=True,
    ).stdout.strip()
    return Path(shared_git_folder) / "heavy-work.lock"


def wait_for_turn(lock, command):
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        lock.seek(0)
        print(f"Waiting for other heavy work to finish: {lock.read().strip()}",
              file=sys.stderr, flush=True)
        fcntl.flock(lock, fcntl.LOCK_EX)
    lock.seek(0)
    lock.truncate()
    lock.write(f"{Path(command[0]).name} in {os.getcwd()} (process {os.getpid()})\n")
    lock.flush()


def start_in_own_group():
    os.setpgrp()
    os.nice(LOW_PRIORITY)


def run(command):
    process = subprocess.Popen(
        command, env={**os.environ, QUEUED: "1"}, preexec_fn=start_in_own_group,
    )

    def stop_group(received, frame):
        with suppress(ProcessLookupError, PermissionError):
            if process.returncode is None:
                os.killpg(process.pid, received)

    for stop in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(stop, stop_group)
    status = process.wait()
    return 128 - status if status < 0 else status


def main():
    command = sys.argv[1:]
    if not command:
        print("scripts/one-at-a-time.py COMMAND [ARGUMENT...]", file=sys.stderr)
        return 2
    if os.environ.get(QUEUED):
        os.execvp(command[0], command)
    with lock_path().open("a+") as lock:
        wait_for_turn(lock, command)
        return run(command)


if __name__ == "__main__":
    sys.exit(main())
