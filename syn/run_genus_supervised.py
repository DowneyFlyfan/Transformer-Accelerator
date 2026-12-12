"""Run Genus inside its container, catching a failed stage even if Genus stalls."""

import json
import os
import re
import select
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path


STAGE_FAILURE = re.compile(rb"\s*Info\s*:\s*Synthesizing failed\.\s*\[SYNTH-3\]\s*")
TERMINATION_GRACE_SECONDS = 2
RETURN_ADVISORY_SECONDS = 15 * 60


class GenericReturnNotice:
    """Alert once if the top-level generic pass finishes but Tcl never regains control."""

    def __init__(self, pid, delay):
        self.pid = pid
        self.delay = delay
        self.top = None
        self.completed_at = None
        self.sent = False

    def read_line(self, line):
        if line.startswith(b"TRI_GENUS_STAGE_BEGIN "):
            fields = line.split()
            self.top = fields[2] if len(fields) == 3 and fields[1] == b"generic" else None
            self.completed_at = None
        elif line == b"TRI_GENUS_STAGE_RETURN generic":
            self.top = None
            self.completed_at = None
        elif self.top and self.completed_at is None:
            expected = b": Done synthesizing '" + self.top + b"' to generic gates."
            if line.strip() == expected:
                self.completed_at = time.monotonic()

    def next_deadline(self):
        if self.completed_at is not None and not self.sent:
            return self.completed_at + self.delay
        return None

    def publish_if_due(self):
        deadline = self.next_deadline()
        if deadline is None or time.monotonic() < deadline:
            return
        self.sent = True
        record = {"event": "genus_stage_return_delayed", "stage": "generic",
                  "top": self.top.decode("utf-8", errors="replace"),
                  "run_id": os.environ.get("TRI_GENUS_RUN_ID"), "native_pid": self.pid,
                  "observed_unix_seconds": time.time(),
                  "elapsed_since_native_completion_seconds": time.monotonic() - self.completed_at}
        path = Path("checkpoint-delayed.json")
        tmp = path.with_suffix(".pending")
        try:
            with tmp.open("x") as stream:
                json.dump(record, stream)
                stream.write("\n")
            os.replace(tmp, path)
        except OSError as exc:
            print("Cannot save Genus checkpoint advisory:", exc, file=sys.stderr, flush=True)
        print(json.dumps(record), file=sys.stderr, flush=True)


def leader_exit_fd(pid):
    # Some container profiles deny pidfd_open. waitid also identifies this exact
    # leader and leaves it unreaped while its final output is processed.
    try:
        return os.pidfd_open(pid)
    except (AttributeError, OSError):
        reader, writer = os.pipe()

        def wait_for_leader():
            try:
                os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT)
            finally:
                os.close(writer)

        threading.Thread(target=wait_for_leader, daemon=True).start()
        return reader


def signal_group(pid, signum):
    try:
        os.killpg(pid, signum)
    except ProcessLookupError:
        pass


def supervise(command, advisory_seconds=RETURN_ADVISORY_SECONDS):
    child = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, start_new_session=True)
    deadline = None
    partial = b""
    exit_fd = None
    notice = GenericReturnNotice(child.pid, advisory_seconds)
    try:
        stream = child.stdout.fileno()
        os.set_blocking(stream, False)
        exit_fd = leader_exit_fd(child.pid)
        inputs = [exit_fd, stream]
        while exit_fd in inputs:
            timers = [d for d in (deadline, notice.next_deadline()) if d is not None]
            timeout = max(0, min(timers) - time.monotonic()) if timers else None
            ready, _, _ = select.select(inputs, [], [], timeout)
            if exit_fd in ready:
                inputs.remove(exit_fd)
            try:
                data = os.read(stream, 65536) if stream in inputs else b""
            except BlockingIOError:
                data = b""
            if data:
                sys.stdout.buffer.write(data)
                sys.stdout.buffer.flush()
                # Drain all bytes written by the leader before handling its exit.
                if exit_fd not in inputs:
                    inputs.append(exit_fd)
            elif stream in ready:
                inputs.remove(stream)
            if deadline is None:
                lines = (partial + data).split(b"\n")
                partial = lines.pop() if stream in inputs and exit_fd in inputs else b""
                for line in lines:
                    notice.read_line(line.rstrip(b"\r"))
                if any(STAGE_FAILURE.fullmatch(line) for line in lines):
                    deadline = time.monotonic() + TERMINATION_GRACE_SECONDS
                    signal_group(child.pid, signal.SIGTERM)
                else:
                    notice.publish_if_due()
            if deadline is not None and time.monotonic() >= deadline:
                break

        if deadline is not None:
            # Keep the leader unreaped until the last group signal, so a reused
            # process identifier can never direct it at somebody else's job.
            time.sleep(max(0, deadline - time.monotonic()))
            signal_group(child.pid, signal.SIGKILL)
            # A server started in another group might still hold the pipe open.
            os.set_blocking(stream, False)
            while True:
                try:
                    data = os.read(stream, 65536)
                except BlockingIOError:
                    break
                if not data:
                    break
                sys.stdout.buffer.write(data)
            sys.stdout.buffer.flush()
        status = child.wait()
        if deadline is not None:
            print("Genus supervisor received terminal stage failure [SYNTH-3].",
                  file=sys.stderr, flush=True)
            return 1
        return 128 - status if status < 0 else status
    finally:
        if exit_fd is not None:
            os.close(exit_fd)
        child.stdout.close()
        if child.returncode is None:
            signal_group(child.pid, signal.SIGKILL)
            child.wait()


if __name__ == "__main__":
    if len(sys.argv) < 3 or sys.argv[1] != "--":
        sys.exit("Usage: python3 run_genus_supervised.py -- genus [arguments...]")
    sys.exit(supervise(sys.argv[2:]))
