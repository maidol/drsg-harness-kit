#!/usr/bin/env python3
"""MCP entry points for Codex.

  codex-mcp.py events    the drsg-events server for the registered project that
                         holds the current directory; no tools anywhere else
  codex-mcp.py headers   the memory server's Authorization header as JSON, read
                         on each connection so config.toml holds no token
  codex-mcp.py statusline
                         the footer with the Event lane. A server of its own:
                         Codex gives up on a footer that comes late, and the
                         events server is busy during a commit
"""
import json
import os
import subprocess
import sys

import codex_project

ALLOWED = ("event_list", "event_post", "event_reply", "event_fetch")
# Only for a session that may own Events (codex_owner).
OWNER = ("event_done", "event_take", "commit_auth_apply")


def events():
    root = codex_project.find(os.getcwd())
    env = codex_project.session_env(root)
    os.environ.clear()
    os.environ.update(env)
    # Without a registered project nothing may be read from this directory.
    sys.argv = ["mcp_events.py", root or os.path.join(codex_project.memory_dir(), "no-project")]
    import mcp_events
    owner = bool(mcp_events.ev._claude_process()[0])
    allowed = (ALLOWED + (OWNER if owner else ())) if root else ()
    mcp_events.TOOLS[:] = [tool for tool in mcp_events.TOOLS if tool["name"] in allowed]
    call = mcp_events.call_tool

    def call_allowed(name, args, token):
        if name not in allowed:
            raise ValueError("%s is not available in %s" % (
                name, "this Codex session; it needs one started with codex --no-daemon"
                if name in OWNER else "a Codex session"))
        return call(name, args, token)

    mcp_events.call_tool = call_allowed
    mcp_events.main()


FOOTER = "ui://drsg-harness-kit/statusline"
FOOTER_TOOL = {
    "name": "statusline", "title": "drsg-harness-kit: Event lane",
    "description": "Draws the footer of the Codex terminal.", "inputSchema": {"type": "object", "properties": {}},
    # Not offered to the model.
    "_meta": {"ui": {"visibility": ["app"]},
              "openai/ui": {"entrypoints": [{"type": "statusline", "resourceUri": FOOTER}]}}}


def lane():
    """The label of this process's session; its lane cannot change while it runs."""
    tools = os.path.dirname(os.path.abspath(__file__))
    try:
        sys.path.insert(0, os.path.join(tools, "templates", "hooks"))
        import drsg_hook_common
        if drsg_hook_common._claude_pid() is None:
            return "lane:只读"
        return subprocess.run([sys.executable, os.path.join(tools, "lane-label.py")], text=True,
                              capture_output=True, timeout=3).stdout or "lane:?"
    except Exception:
        return "lane:?"


def footer(state, label):
    """What Codex shows by default, then the context used and the lane."""
    def get(*path):
        value = state
        for name in path:
            value = value.get(name) if isinstance(value, dict) else None
        return value

    name = str(get("thread", "name") or "")
    model = " ".join(str(part) for part in (get("thread", "model", "display_name"),
                                            get("thread", "model", "reasoning_level")) if part)
    cwd, home = str(get("thread", "workspace", "cwd") or ""), os.path.expanduser("~")
    used = get("thread", "usage", "context", "used_percentage")
    fields = ((model, "status-model"),
              ("~" + cwd[len(home):] if cwd == home or cwd.startswith(home + os.sep) else cwd, "status-path"),
              # The kit's wake-up message says nothing about the session.
              ("" if name.startswith("【待办轮询】") else name[:60], None),
              ("" if used is None else "Context %d%% used" % used, "status-usage"),
              (label if cwd and codex_project.find(cwd) else "", "status-state"))
    children = []
    for text, color in fields:
        if text:
            children += [" · "] if children else []
            children.append({"type": "text", "props": {"color": color} if color else {}, "children": [text]})
    return {"type": "text", "props": {}, "children": children}


def statusline():
    env = codex_project.session_env(codex_project.find(os.getcwd()))
    os.environ.clear()
    os.environ.update(env)
    label = None
    for line in sys.stdin:
        request = json.loads(line)
        method, params = request.get("method"), request.get("params") or {}
        if request.get("id") is None:
            continue
        reply = {"jsonrpc": "2.0", "id": request["id"]}
        if method == "initialize":
            reply["result"] = {"protocolVersion": params.get("protocolVersion") or "2025-06-18",
                               "capabilities": {"tools": {}, "resources": {}},
                               "serverInfo": {"name": "drsg-statusline", "version": "1.0.0"}}
        elif method == "ping":
            reply["result"] = {}
        elif method == "tools/list":
            reply["result"] = {"tools": [FOOTER_TOOL]}
        elif method == "resources/list":
            reply["result"] = {"resources": [{"name": "statusline", "uri": FOOTER, "mimeType": "application/json"}]}
        elif method == "resources/read" and params.get("uri") == FOOTER:
            label = label or lane()
            state = (params.get("_meta") or {}).get("com.openai/codex-statusline-state") or {}
            reply["result"] = {"contents": [{"uri": FOOTER, "mimeType": "application/json",
                                             "text": json.dumps(footer(state, label), ensure_ascii=False)}]}
        else:
            reply["error"] = {"code": -32601, "message": "unknown method %r" % method}
        print(json.dumps(reply), flush=True)


def headers():
    token = ""
    with open(os.path.join(codex_project.memory_dir(), "env"), encoding="utf-8") as stream:
        for line in stream:
            if line.startswith("DRSG_TOKEN="):
                token = line.split("=", 1)[1].strip().strip("\"'")
    print(json.dumps({"Authorization": "Bearer " + token}))


if __name__ == "__main__":
    {"events": events, "headers": headers, "statusline": statusline}[sys.argv[1]]()
