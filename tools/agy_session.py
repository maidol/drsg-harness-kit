#!/usr/bin/env python3
"""Which Antigravity (agy) session a hook or an MCP call belongs to, and how it waits for Events.

One agy process holds several sessions, so the process and the session id together name
one (event.py, NAMED). agy cannot be woken from outside its sandbox: the session has a
background command that waits for a file of the project to go away, and agy begins a new
turn when a command ends. The poller, which runs outside, removes that file.

Run as a program it is the status line of agy: it prints the name of the directory, the Event
lane of the window and, with the arguments `context` and `quota`, the context used and what is
left of the quotas.
"""
import glob
import hashlib
import json
import os
import re
import sys

import codex_project

ONCE = {"p", "print", "prompt"}
WAIT = "drsg-events-wait"   # what the model types; agy-hook.py puts the real command in its place


def _stat(pid):
    """(start time, parent) of a process."""
    with open("/proc/%d/stat" % pid) as stream:
        fields = stream.read().rsplit(")", 1)[1].split()
    return int(fields[19]), int(fields[1])


def runs(pid, began):
    """Whether the process with this start time is still there."""
    try:
        return _stat(pid)[0] == began
    except OSError:
        return False


def process():
    """([pid, start time], arguments) of the agy process this runs in; None and [] without one."""
    pid = os.getppid()
    while pid > 1:
        try:
            with open("/proc/%d/cmdline" % pid, "rb") as stream:
                argv = stream.read().decode("utf-8", "replace").split("\0")
            start, parent = _stat(pid)
        except (OSError, IndexError):
            break
        if os.path.basename(argv[0]) == "agy":
            return [pid, start], argv[1:]
        pid = parent
    return None, []


def _options(argv):
    return {arg.partition("=")[0].lstrip("-") for arg in argv if arg.startswith("-")}


def once(argv):
    """Whether it answers one prompt and ends."""
    return bool(ONCE & _options(argv))


def owner(argv):
    """Whether its sessions may own Events: a window of its own (--no-server), so that no
    other window shares the process, and somebody to work with."""
    return "--no-server" in argv and not (ONCE | {"hub", "remote-agent"}) & _options(argv)


def lanes(current):
    """The lanes agy was started with; those of a Claude Code session around it are not its own."""
    with open("/proc/%d/environ" % current[0], "rb") as stream:
        started = dict(item.split(b"=", 1) for item in stream.read().split(b"\0") if b"=" in item)
    return "" if b"CLAUDECODE" in started else started.get(b"DRSG_EVENT_LANES", b"").decode("utf-8", "replace")


def name(env, session, current):
    """Names the session in `env` for the kit's scripts, with its lanes."""
    env["DRSG_AGENT_SESSION"] = "%d:%s" % (current[0], session)
    env["DRSG_EVENT_LANES"] = lanes(current)


def staged(root, session, current):
    """Whether Event texts are waiting to be told to this session (event-wake-relay.py)."""
    path = os.path.join(codex_project.memory_dir(), "poller", hashlib.sha1(os.path.realpath(root).encode()).hexdigest()[:12],
                        "%s.%d.%d.wake-relay.json" % (session, *current))
    try:
        with open(path, encoding="utf-8") as stream:
            return bool(json.load(stream)["items"])
    except (OSError, ValueError, KeyError, TypeError):
        return False


def bell(root, session, pid):
    """The file the waiting command looks at. In the project, which a sandbox shows."""
    return os.path.join(os.path.realpath(root), ".drsg", "agy-wait.%s.%d" % (session, pid))


def ring(root, session, pid):
    try:
        os.unlink(bell(root, session, pid))
    except FileNotFoundError:
        pass   # the session is not waiting: its next hook tells it


def wait(root, session, current):
    """The command that waits, for this session; ends at once when there is something to tell."""
    path = bell(root, session, current[0])
    for old in glob.glob(os.path.join(glob.escape(os.path.dirname(path)), "agy-wait.*")):
        if not os.path.exists("/proc/" + old.rpartition(".")[2]):
            os.unlink(old)
    open(path, "w").close()
    if staged(root, session, current):
        ring(root, session, current[0])
    return ": waits for Events; while [ -e '%s' ] && kill -0 $PPID 2>/dev/null; do sleep 1; done" % path.replace("'", "'\\''")


def waiting(root, session, pid):
    """Whether that command is running."""
    path = bell(root, session, pid).replace("'", "'\\''").encode()
    for entry in os.listdir("/proc"):
        if re.fullmatch(r"\d+", entry):
            try:
                with open("/proc/%s/cmdline" % entry, "rb") as stream:
                    if path in stream.read():
                        return True
            except OSError:
                pass
    return False


def label(state):
    current, argv = process()
    if not codex_project.find(state["cwd"], "antigravity"):
        return ""
    return "lane:" + ((lanes(current) or "default") if owner(argv) else "只读")


def short(tokens):
    return "%.1fM" % (tokens / 1e6) if tokens >= 999500 else "%.0fk" % (tokens / 1000)


def context(state):
    """How much of the context is used, and at what size it is compacted. agy gives the percentage of that
    size, but not always the size: context_window_size is often all the model could hold."""
    window = state["context_window"]
    used, percent = window["total_input_tokens"], window["used_percentage"]
    return ["上下文 %.0f%%" % percent + (" (%s/%s)" % (short(used), short(used * 100 / percent)) if used and percent else "")]


def quotas(state):
    """What is left of the quotas the model counts against, and when they are reset."""
    group = state["model"]["quota_bucket"].rpartition("-")[0]
    parts = []
    for name, said in (("5h", "5小时剩"), ("weekly", "周剩")):
        bucket = state["quota"].get("%s-%s" % (group, name), {})
        if bucket.get("remaining_fraction") is None:
            continue
        seconds = int(bucket["reset_in_seconds"])
        size, unit = next(pair for pair in ((86400, "d"), (3600, "h"), (60, "m")) if seconds >= pair[0] or pair[1] == "m")
        parts.append("%s %.0f%%(%d%s)" % (said, bucket["remaining_fraction"] * 100, seconds // size, unit))
    return parts


def line(text, more):
    """The status line for what agy says about itself."""
    try:
        state = json.loads(text)
        parts = [os.path.basename(state["cwd"]), label(state)]
    except Exception:
        return "lane:?"
    for name, said in (("context", context), ("quota", quotas)):
        try:
            parts += said(state) if name in more else []
        except Exception:
            pass   # not known yet
    return " · ".join(filter(None, parts))


if __name__ == "__main__":
    print(line(sys.stdin.read(), sys.argv[1:]))
