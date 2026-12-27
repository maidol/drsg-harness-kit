#!/usr/bin/env python3
"""What dsh-plugin.mjs runs for an event of a dsh session: `dsh-hook.py <event>`.

The event comes on stdin, as Claude Code would send it, with the session's
directory in `cwd`. Prints {"context": text to add} or nothing. Nothing runs
outside the projects `setup.sh --dsh` listed, and never a project's own scripts.
"""
import json
import os
import sys

import codex_project
import hook_run

HOOKS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "templates", "hooks")
# event -> (scripts, seconds each may take); dsh-plugin.mjs waits a little longer
SCRIPTS = {"SessionStart": (("session_start.py",), 14), "UserPromptSubmit": (("user_prompt.py",), 9)}


def main():
    raw = sys.stdin.buffer.read()
    root = codex_project.find(json.loads(raw)["cwd"], "dsh")
    if not root:
        return
    scripts, timeout = SCRIPTS[sys.argv[1]]
    outputs = hook_run.run([os.path.join(HOOKS, name) for name in scripts], raw,
                           codex_project.session_env(root, "dsh"), timeout)
    for output in hook_run.joined([output for output in outputs if output.strip()]):
        context = json.loads(output).get("hookSpecificOutput", {}).get("additionalContext")
        if context:
            print(json.dumps({"context": context}, ensure_ascii=False))


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        # The plugin writes the exit code to its log; the session goes on.
        sys.exit("[drsg-dsh] %s" % type(exc).__name__)
