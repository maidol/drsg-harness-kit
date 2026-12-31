#!/usr/bin/env python3
"""MCP entry points for Antigravity (agy).

  agy-mcp.py memory    the memory daemon's MCP server over stdio. agy takes fixed
                       headers only, so this adds the token on each request and
                       ~/.gemini/config/mcp_config.json holds none
"""
import json
import os
import sys
import urllib.error
import urllib.request

import codex_config
import codex_project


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


if __name__ == "__main__":
    {"memory": memory}[sys.argv[1]]()
