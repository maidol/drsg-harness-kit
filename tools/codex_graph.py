#!/usr/bin/env python3
"""SessionStart in Codex: start the project's code-graph daemon when it is down.

Claude Code runs `codegraph.sh hook` from the repository's own settings; Codex
runs only codex-hook.py, which calls this for the projects that use Codex.
It reads no input: hook_run.py gives a script its input when the one before is
done, and the wait here must not come on top of those.
"""
import json
import os
import subprocess

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "codegraph.sh")
WAIT = 8    # seconds; Codex gives all scripts of this event together 15


def main():
    project = os.environ["CLAUDE_PROJECT_DIR"]
    # Its own session: a slow start goes on when this process is gone.
    child = subprocess.Popen(["bash", SCRIPT, "hook", "--dir", project], stdin=subprocess.DEVNULL,
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, start_new_session=True)
    try:
        print(child.communicate(timeout=WAIT)[0], end="")
    except subprocess.TimeoutExpired:
        print(json.dumps({"systemMessage": "code graph: the daemon is still starting; until then the graph tools fail. "
                                           "See `%s status --dir %s`." % (SCRIPT, project)}))


if __name__ == "__main__":
    main()
