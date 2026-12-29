#!/usr/bin/env python3
"""Let an agent without kit hooks (opencode, Antigravity) work on Events.

  event-runner.py DIR [--minutes N] -- COMMAND [ARG...]

Waits for Events of the project DIR like a session does, without a model, and holds
the project's Event-owner lease. For each wake-up it runs COMMAND once in DIR with the
text about the new Events as its last argument, and waits for it to end. Lanes come
from DRSG_EVENT_LANES. The agent needs the drsg-events MCP server (tools/README.md).
"""
import argparse
import contextlib
import hashlib
import importlib.util
import io
import os
import shutil
import signal
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))


def load_poller():
    spec = importlib.util.spec_from_file_location("event_poller", os.path.join(HERE, "event-poller.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def say(text):
    print(time.strftime("%H:%M:%S ") + text, flush=True)


def run(command, project, minutes):
    """The command's exit code; None when it took too long. Nothing of it is left."""
    child = subprocess.Popen(command, cwd=project, stdin=subprocess.DEVNULL, start_new_session=True)
    try:
        return child.wait(minutes * 60)
    except subprocess.TimeoutExpired:
        return None
    finally:
        with contextlib.suppress(ProcessLookupError):
            os.killpg(child.pid, signal.SIGKILL)
        child.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("project", metavar="DIR")
    parser.add_argument("--minutes", type=float, default=60, help="stop a run after this long (default 60)")
    parser.add_argument("command", nargs="+", metavar="COMMAND", help="after --")
    args = parser.parse_args()
    project = os.path.realpath(args.project)
    if not os.path.isfile(os.path.join(project, ".drsg", "env")):
        sys.exit("ERROR: %s has no .drsg/env; run setup.sh --project %s first" % (project, project))
    name = args.command[0]
    if not shutil.which(os.path.join(project, name) if "/" in name else name):
        sys.exit("ERROR: %s is not a command here" % name)
    # This process is the owner; the MCP server that the command starts asks who is.
    os.environ["EVENT_POLL_OWNER_PID"] = str(os.getpid())
    os.environ["CLAUDE_PROJECT_DIR"] = project
    poller = load_poller()
    pid, start = os.getpid(), poller.proc_start(os.getpid())
    sid = "runner-%d" % pid
    state = os.path.join(poller.STATE_ROOT, hashlib.sha1(project.encode()).hexdigest()[:12])
    os.makedirs(state, exist_ok=True)
    for number in (signal.SIGTERM, signal.SIGHUP):
        if signal.getsignal(number) != signal.SIG_IGN:   # nohup
            signal.signal(number, lambda *_: sys.exit(0))
    say("waiting for Events of %s" % project)
    try:
        while True:
            text = io.StringIO()
            with contextlib.redirect_stderr(text):
                woken = poller.poll(project, state, sid) == 2
            if not woken:                                # the lease went to another session
                time.sleep(poller.TICK)
                continue
            # What the poller keeps for a prompt hook to repeat. There is none here to
            # take it, and when that file is full the poller wakes nobody any more.
            with poller.Locked(state):
                poller.relay_module().cleanup(poller._relay_context(), state, sid, pid, start)
            say("running %s" % name)
            code = run(args.command + [text.getvalue()], project, args.minutes)
            say("stopped after %g minutes" % args.minutes if code is None else "ended with %d" % code)
    except KeyboardInterrupt:
        pass
    finally:
        poller.release(state, sid, pid, start)


if __name__ == "__main__":
    main()
