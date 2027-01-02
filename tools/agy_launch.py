#!/usr/bin/env python3
"""Start Antigravity (agy) the way the kit needs it: `agy_launch.py ARGS...`, called by the
shell function in agy-shell.sh.

In a project that uses the kit from agy, a window gets --no-server (only such a session
may own Events), the lane menu, the directory, the lane and the usage in the status line, and an
opening line: the hooks of agy begin with the first message. With AGY_WAIT=1 the model answers it and
starts the command that waits for Events; otherwise agy-hook.py does, without the model.
Every session of the project, `agy -p` too, is compacted at the size .drsg/agy-compact names.
Everything else runs as typed. This process becomes agy (exec).
"""
import json
import os
import re
import shlex
import shutil
import signal
import sys

import codex_launch
import codex_project

HERE = os.path.dirname(os.path.abspath(__file__))
OPENING = "kit-opening"   # one plain word: for anything longer agy has a small model make up a title
# agy 1.6 options that take a value; any other option counts as a switch.
VALUES = {"add-dir", "agent", "conversation", "resume", "r", "effort", "hub-port", "input-format", "json-schema", "log-file", "mode",
          "model", "output-format", "p", "print", "prompt", "print-timeout", "project", "i", "prompt-interactive", "settings"}
ONCE = {"p", "print", "prompt"}
# Not a window of this terminal in this directory, or not one with a process of its own.
ELSEWHERE = ONCE | {"h", "help", "version", "hub", "server", "remote-agent"}
COMPACT = "AGY_CLI_AUTO_COMPACT_OVERRIDE"   # agy's own variable; it has no setting for this
LEAST = 50000   # tokens. agy 1.6.7 fails on every message with 20000: its own instructions do not fit


def parse(argv):
    """(whether there is a word that belongs to no option, the options' names)."""
    options, rest = set(), iter(argv)
    for arg in rest:
        if not arg.startswith("-"):
            return True, options   # a command such as `agy mcp`
        name, given, _ = arg.lstrip("-").partition("=")
        options.add(name)
        if name in VALUES and not given:
            next(rest, "")
    return False, options


def status_line():
    """--settings for this start only, so the user's settings file stays as it is; none when it has a status line.
    Of the context used agy draws only the percentage, and of the quotas only the one with the least left,
    so agy_session.py draws both and agy neither. What the user chose in usageIndicators stays."""
    own = {}
    try:
        with open(os.path.join(os.path.expanduser("~"), ".gemini", "antigravity-cli", "settings.json"), encoding="utf-8") as stream:
            own = json.load(stream)
        if "statusLine" in own:
            return []
    except FileNotFoundError:
        pass
    except (OSError, ValueError, TypeError):
        return []
    command = "python3 %s" % shlex.quote(os.path.join(HERE, "agy_session.py"))
    chosen = own.get("usageIndicators", ["context", "quota"]) or []
    command += "".join(" " + name for name in ("context", "quota") if name in chosen)
    settings = {"statusLine": {"type": "command", "command": command, "stack_with_default": True}}
    if "usageIndicators" not in own:
        settings["usageIndicators"] = []
    return ["--settings", json.dumps(settings)]


def compact(argv, env):
    """Put the size at which the project's sessions are compacted into `env`; a variable set by hand wins.
    agy says nothing about a value it cannot use, so this does."""
    command, options = parse(argv)
    root = codex_project.find(".", "antigravity")
    if not root or command or options & (ELSEWHERE - ONCE) or COMPACT in env:
        return
    path = os.path.join(root, ".drsg", "agy-compact")
    try:
        with open(path, encoding="utf-8") as stream:
            size = stream.read().strip()
    except FileNotFoundError:
        return
    except (OSError, ValueError):
        size = ""
    number = re.fullmatch(r"([0-9]+)([Kk]?)", size)
    if number and int(number[1]) * (1000 if number[2] else 1) >= LEAST:
        env[COMPACT] = size
    else:
        print("drsg: %s is not used: write one number of tokens, at least %d, such as 300000 or 300K" % (path, LEAST), file=sys.stderr)


def prepare(argv, env):
    """The arguments to run agy with, or an exit code; changes `env`."""
    command, options = parse(argv)
    root = codex_project.find(".", "antigravity")
    if not root or command or options & ELSEWHERE:
        return argv
    code = codex_launch.pick_lanes(root, env, "agy", "AGY_PICK_LANES")
    if code:
        return code
    return ((["--no-server"] if "no-server" not in options else []) + ([] if "settings" in options else status_line()) + argv
            + ([] if options & {"i", "prompt-interactive"} else ["-i", OPENING]))


def main(argv):
    env, planned = dict(os.environ), argv
    try:
        compact(argv, env)
        if env.get("AGY_PICK_FORCE_TTY") == "1" or sys.stdin.isatty() and sys.stdout.isatty():   # the variable: tests only
            planned = prepare(argv, env)
    except Exception as exc:
        print("drsg: starting agy as typed (%s: %s)" % (type(exc).__name__, exc), file=sys.stderr)
        planned, env = argv, dict(os.environ)
    if isinstance(planned, int):
        return planned
    argv = planned
    program = shutil.which("agy")
    if not program:
        print("agy: command not found", file=sys.stderr)
        return 127
    for name in ("SIGPIPE", "SIGXFSZ"):   # Python ignores them, and exec would pass that on
        signal.signal(getattr(signal, name), signal.SIG_DFL)
    os.execve(program, ["agy"] + argv, env)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
