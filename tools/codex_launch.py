#!/usr/bin/env python3
"""Start Codex the way the kit needs it: `codex_launch.py ARGS...`, called by the
shell function in codex-shell.sh.

In a project that uses the kit from Codex, an interactive start gets --no-daemon
(only such a session may own Events), the lane menu, and an opening line. Codex
runs SessionStart with the first message only; the opening line is that message,
and codex-hook.py stops it, so no model is called. Everything else runs as typed.
This process becomes Codex (exec): nothing stays in between.
"""
import importlib.util
import os
import shutil
import signal
import sys
import time

import codex_project

HERE = os.path.dirname(os.path.abspath(__file__))
OPENING = "接待办（由 kit 自动发送）"
# Codex 0.180 options that take a value; any other option counts as a switch.
VALUES = {"-c", "--config", "--enable", "--disable", "--remote", "--remote-auth-token-env", "--env", "-i", "--image",
          "-m", "--model", "--local-provider", "-p", "--profile", "-s", "--sandbox", "-C", "--cd", "--add-dir",
          "-a", "--ask-for-approval"}
COMMANDS = {"agents", "exec", "e", "review", "login", "logout", "mcp", "mcp-server", "plugin", "app-server",
            "remote-control", "completion", "update", "doctor", "sandbox", "debug", "apply", "a", "queue", "archive",
            "delete", "migrate-rollouts", "migrate-nfs-db", "unarchive", "cloud", "exec-server", "features", "help"}
# Not a session of this terminal in this directory.
ELSEWHERE = {"-h", "--help", "-V", "--version", "--remote", "--cloud", "--worktree"}


def parse(argv):
    """(words, options, directory): what is not an option, the options' names, -C."""
    words, options, directory = [], set(), "."
    rest = iter(argv)
    for arg in rest:
        if arg == "--":
            words = (words or [""]) + list(rest)   # a prompt, never a command
            break
        if not arg.startswith("-"):
            words.append(arg)
            continue
        name, given, value = arg.partition("=")
        if not arg.startswith("--") and len(arg) > 2:
            name, given, value = arg[:2], "=", arg[2:].lstrip("=")
        options.add(name)
        if name in VALUES and not given:
            value = next(rest, "")
        if name in ("-C", "--cd"):
            directory = value
    return words, options, directory


def wants_opening(words, options):
    if options & {"-i", "--image"}:
        return False   # the images belong to the user's first message
    if words[:1] in (["resume"], ["fork"]):
        # Without a session named, Codex shows a list and has no place for it.
        return len(words) == (1 if "--last" in options else 2)
    return not words


def trusted(options):
    """Whether the hooks that stop the opening line will run."""
    if "--dangerously-bypass-hook-trust" in options:
        return True
    try:
        import codex_config
        return not {"SessionStart", "UserPromptSubmit"} & set(codex_config.untrusted())
    except Exception:
        return False


def pick_lanes(root, env, agent="Codex", switch="CODEX_PICK_LANES"):
    """Lets the user choose; returns an exit code when the agent must not start."""
    # CLAUDECODE next to it: inherited from a Claude Code session, not set by the user.
    leaked = env.pop("CLAUDECODE", None) and "DRSG_EVENT_LANES" in env
    if leaked:
        print("Ignoring DRSG_EVENT_LANES=%s inherited from a Claude session (CLAUDECODE is set); "
              "unset CLAUDECODE to pin a lane by hand." % env.pop("DRSG_EVENT_LANES"), file=sys.stderr)
    if ("DRSG_EVENT_LANES" in env or env.get(switch) == "0"
            or not os.path.isfile(os.path.join(root, ".drsg", "lanes"))):
        return 0
    try:
        spec = importlib.util.spec_from_file_location("lane_picker", os.path.join(HERE, "claude-lane-picker.py"))
        picker = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(picker)
        chosen = picker.run(os.path.realpath(root))
    except KeyboardInterrupt:
        return 130
    except Exception as exc:
        print("ERROR: lane picker failed (%s); %s was not started. Set %s=0 to bypass." % (exc, agent, switch), file=sys.stderr)
        return 1
    if isinstance(chosen, str):
        env["DRSG_EVENT_LANES"] = chosen
        return 0
    return chosen


def prepare(argv, env):
    """The arguments to run Codex with, or an exit code; changes `env`."""
    words, options, directory = parse(argv)
    root = codex_project.find(directory)
    if not root or options & ELSEWHERE or words[:1] and words[0] in COMMANDS:
        return argv
    code = pick_lanes(root, env)
    if code:
        return code
    extra = [OPENING] if wants_opening(words, options) else []
    if extra and not trusted(options):
        print("Codex hooks are not trusted yet: trust them when Codex asks, then send a first message.", file=sys.stderr)
        extra = []
    return ([] if "--no-daemon" in options else ["--no-daemon"]) + argv + extra


def ready(root, sid):
    """What the terminal shows in place of an answer to the opening line."""
    if not root:
        return "这个会话的目录没有为 Codex 启用 kit，收不到 Event。"
    sys.path.insert(0, os.path.join(HERE, "templates", "hooks"))
    import hashlib
    import drsg_hook_common as common
    pid = common._claude_pid()
    if pid is None:
        return common.CODEX_EVENTS
    state = os.path.join(codex_project.memory_dir(), "poller",
                         hashlib.sha1(os.path.realpath(root).encode()).hexdigest()[:12])
    lanes = common._hook_lanes(pid)
    for _ in range(30):   # the poller was started a moment ago
        leases = {lane: common._hook_lease(state, lane) for lane in lanes}
        if all(leases.values()):
            break
        time.sleep(0.1)
    mine, others, free = [], [], []
    for lane, lease in leases.items():
        name = "默认车道" if lane == "*" else "车道 " + lane
        if not lease:
            free.append(name)
        elif (lease.get("session_id"), lease.get("pid")) == (sid, pid):
            mine.append(name)
        else:
            others.append("%s（会话 %s，pid %s）" % (name, str(lease.get("session_id"))[:8], lease.get("pid")))
    return "".join((
        "已就绪：本会话负责%s，有新 Event 会自动开始处理。" % "、".join(mine) if mine else "",
        "%s由别的会话负责，它退出后本会话接手。" % "、".join(others) if others else "",
        "%s还没有会话负责，本会话稍后会接手。" % "、".join(free) if free else ""))


def main(argv):
    env = dict(os.environ)
    terminal = env.get("CODEX_PICK_FORCE_TTY") == "1" or sys.stdin.isatty() and sys.stdout.isatty()   # tests only
    if terminal:
        try:
            planned = prepare(argv, env)
        except Exception as exc:
            print("drsg: starting codex as typed (%s: %s)" % (type(exc).__name__, exc), file=sys.stderr)
            planned, env = argv, dict(os.environ)
        if isinstance(planned, int):
            return planned
        argv = planned
    program = shutil.which("codex")
    if not program:
        print("codex: command not found", file=sys.stderr)
        return 127
    for name in ("SIGPIPE", "SIGXFSZ"):   # Python ignores them, and exec would pass that on
        signal.signal(getattr(signal, name), signal.SIG_DFL)
    os.execve(program, ["codex"] + argv, env)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
