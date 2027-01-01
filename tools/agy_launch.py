#!/usr/bin/env python3
"""Start Antigravity (agy) the way the kit needs it: `agy_launch.py ARGS...`, called by the
shell function in agy-shell.sh.

In a project that uses the kit from agy, a window gets --no-server (only such a session
may own Events), the lane menu, the lane and the usage in the status line, and an opening
line: the hooks of agy begin with the first message. With AGY_WAIT=1 the model answers it and
starts the command that waits for Events; otherwise agy-hook.py does, without the model.
Everything else runs as typed. This process becomes agy (exec).
"""
import json
import os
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
# Not a window of this terminal in this directory, or not one with a process of its own.
ELSEWHERE = {"p", "print", "prompt", "h", "help", "version", "hub", "server", "remote-agent"}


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
    agy draws the context used, but only when told to (usageIndicators); what the user chose there stays.
    Of the quotas it would draw only the one with the least left, so agy_session.py draws them."""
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
    if "quota" in (own.get("usageIndicators", ["quota"]) or []):
        command += " quota"
    settings = {"statusLine": {"type": "command", "command": command, "stack_with_default": True}}
    if "usageIndicators" not in own:
        settings["usageIndicators"] = ["context"]
    return ["--settings", json.dumps(settings)]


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
    env = dict(os.environ)
    if env.get("AGY_PICK_FORCE_TTY") == "1" or sys.stdin.isatty() and sys.stdout.isatty():   # the variable: tests only
        try:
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
