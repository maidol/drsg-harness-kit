#!/usr/bin/env python3
"""MCP entry points for Codex.

  codex-mcp.py events    the drsg-events server for the registered project that
                         holds the current directory; no tools anywhere else
  codex-mcp.py headers   the memory server's Authorization header as JSON, read
                         on each connection so config.toml holds no token
"""
import json
import os
import sys

import codex_project

# A Codex session is not an Event owner and does not commit on authorization.
ALLOWED = ("event_list", "event_post", "event_reply")


def events():
    root = codex_project.find(os.getcwd())
    env = codex_project.session_env(root)
    os.environ.clear()
    os.environ.update(env)
    # Without a registered project nothing may be read from this directory.
    sys.argv = ["mcp_events.py", root or os.path.join(codex_project.memory_dir(), "no-project")]
    import mcp_events
    allowed = ALLOWED if root else ()
    mcp_events.TOOLS[:] = [tool for tool in mcp_events.TOOLS if tool["name"] in allowed]
    call = mcp_events.call_tool

    def call_allowed(name, args, token):
        if name not in allowed:
            raise ValueError("%s is not available in a Codex session" % name)
        return call(name, args, token)

    mcp_events.call_tool = call_allowed
    mcp_events.main()


def headers():
    token = ""
    with open(os.path.join(codex_project.memory_dir(), "env"), encoding="utf-8") as stream:
        for line in stream:
            if line.startswith("DRSG_TOKEN="):
                token = line.split("=", 1)[1].strip().strip("\"'")
    print(json.dumps({"Authorization": "Bearer " + token}))


if __name__ == "__main__":
    {"events": events, "headers": headers}[sys.argv[1]]()
