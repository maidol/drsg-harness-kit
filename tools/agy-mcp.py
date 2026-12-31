#!/usr/bin/env python3
"""MCP entry points for Antigravity (agy).

  agy-mcp.py memory    the memory daemon's MCP server over stdio. agy takes fixed
                       headers only, so this adds the token on each request and
                       ~/.gemini/config/mcp_config.json holds none
  agy-mcp.py events    the drsg-events server for the registered project that holds the
                       current directory; no tools anywhere else. agy keeps one for all
                       sessions of a window and names the session in each call
"""
import json
import os
import sys
import urllib.error
import urllib.request

import agy_session
import codex_config
import codex_project

AGENT, NAMES = "antigravity", "antigravity.google/"
READS = ("event_list", "event_fetch")
ALLOWED = READS + ("event_post", "event_reply")
OWNER = ("event_done", "event_take", "commit_auth_apply")   # only in a window that may own Events


def token():
    with open(os.path.join(codex_project.memory_dir(), "env"), encoding="utf-8") as stream:
        for line in stream:
            if line.startswith("DRSG_TOKEN="):
                return line.split("=", 1)[1].strip().strip("\"'")
    return ""


def messages(response):
    """The JSON texts of an answer: one body, or the events of a stream."""
    if "text/event-stream" not in (response.headers.get("Content-Type") or ""):
        body = response.read().decode("utf-8").strip()
        if body:
            yield body
        return
    for line in response:
        text = line.decode("utf-8").rstrip("\r\n")
        if text.startswith("data:") and text[5:].strip():
            yield text[5:].strip()


def memory():
    url, session = codex_config.tables()["mcp_servers.drsg"]["url"], None
    for line in sys.stdin:
        if not line.strip():
            continue
        request = json.loads(line)
        try:
            headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                       "Authorization": "Bearer " + token()}
            if session and request.get("method") != "initialize":
                headers["Mcp-Session-Id"] = session
            with urllib.request.urlopen(urllib.request.Request(url, line.encode("utf-8"), headers), timeout=120) as response:
                session = response.headers.get("Mcp-Session-Id") or session
                for text in messages(response):
                    print(text, flush=True)
        except (OSError, ValueError) as exc:
            if request.get("id") is not None:
                reason = "HTTP %d" % exc.code if isinstance(exc, urllib.error.HTTPError) else type(exc).__name__
                print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "error": {
                    "code": -32603, "message": "the memory daemon did not answer (%s)" % reason}}), flush=True)


def events():
    root = codex_project.find(os.getcwd(), AGENT)
    env = codex_project.session_env(root, AGENT)
    os.environ.clear()
    os.environ.update(env)
    # Without a registered project nothing may be read from this directory.
    sys.argv = ["mcp_events.py", root or os.path.join(codex_project.memory_dir(), "no-project")]
    import mcp_events
    current, argv = agy_session.process()
    may = agy_session.owner(argv)
    offered, caller = (ALLOWED + (OWNER if may else ())) if root else (), {}
    mcp_events.TOOLS[:] = [tool for tool in mcp_events.TOOLS if tool["name"] in offered]
    call = mcp_events.call_tool

    def requests(stream):
        """The lines agy sends; `caller` is what it says about the one being answered."""
        for line in stream:
            caller.clear()
            try:
                caller.update(json.loads(line)["params"]["_meta"])
            except (ValueError, KeyError, TypeError):
                pass
            yield line

    def call_allowed(name, args, token):
        session = caller.get(NAMES + "conversation_id")
        if name not in offered:
            raise ValueError("%s is not available in %s" % (name, "this Antigravity session; it needs one started with "
                                                            "agy --no-server" if name in OWNER else "an Antigravity session"))
        below = caller.get(NAMES + "root_conversation_id", session) not in ("", session)
        if name not in READS and below:
            text = "%s is not available in a sub-agent; leave it to the agent that started you" % name
            raise mcp_events.ev.FieldRejected("arguments", text, "invalid_argument", text)
        os.environ.pop("DRSG_AGENT_SESSION", None)
        if may and session and not below:
            agy_session.name(os.environ, session, current)
        return call(name, args, token)

    mcp_events.call_tool = call_allowed
    sys.stdin = requests(sys.stdin)
    mcp_events.main()


if __name__ == "__main__":
    {"memory": memory, "events": events}[sys.argv[1]]()
