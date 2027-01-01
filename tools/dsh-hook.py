#!/usr/bin/env python3
"""What dsh-plugin.mjs runs for an event of a dsh session: `dsh-hook.py <event>`.

The event comes on stdin, as Claude Code would send it, with the session's
directory in `cwd`. Prints {"context": text to add} (with a "title" for a session
that began with this Event), {"remind": text} before a turn ends, {"deny": reason},
{"ask": {language: question}}, {"stop": true} for a wake-up with nothing left to
do, or nothing. `Poll` becomes the poller: exit code 2 when there is an Event.
`Events` becomes the server of the Event tools, for one request; `Lanes` becomes
the lane menu, whose answers dsh-lanes.py describes. `Closed` is a session that was
compacted and is now archived or gone, `Ended` one that worked and is now archived or gone.
Nothing runs outside the projects `setup.sh --dsh` listed, and never a project's
own scripts.
"""
import glob
import json
import os
import sys
import tempfile

import codex_project
import dsh_transcript
import hook_run

HERE = os.path.dirname(os.path.abspath(__file__))
# event -> (scripts, seconds each may take); dsh-plugin.mjs waits a little longer
SCRIPTS = {"SessionStart": (("templates/hooks/session_start.py",), 14),
           "Rules": (("codex_agents.py",), 9),
           "UserPromptSubmit": (("event-wake-relay.py", "templates/hooks/user_prompt.py"), 9),
           "Wake": (("event-wake-relay.py",), 5),
           "SessionEnd": (("event-poller.py",), 5),
           "Stop": (("textual-tool-call-guard.py", "reviewer-assist-stop-guard.py"), 8),
           "Ended": (("templates/hooks/session_end.py",), 20),
           "PreCompact": (("templates/hooks/compact_handoff.py",), 8),
           "PostCompact": (("templates/hooks/compact_handoff.py",), 8),
           "Closed": (("templates/hooks/compact_handoff.py",), 8),
           "PreToolUse": (("sensitive-file-read-guard.py", "templates/hooks/pre_tool_use.py",
                           "templates/hooks/superpowers-doc-guard.py"), 8)}
REMINDER = "【停下前提醒】这条消息由 kit 自动发送，不是用户输入，也不构成用户授权。"
# dsh's tool -> (the name the guards know, their argument: dsh's)
TOOLS = {"bash": ("Bash", {"command": "command"}),
         "read": ("Read", {"file_path": "file_path"}),
         "read_image": ("Read", {"file_path": "file_path"}),
         "grep": ("Grep", {"path": "path", "glob": "include"}),
         "write": ("Write", {"file_path": "file_path"}),
         "edit": ("Edit", {"file_path": "file_path"}),
         "apply_patch": ("apply_patch", {"command": "input"})}
GRAPH = "mcp__codegraph__graph_cypher"


def translated(payload):
    """The payload of a tool call as the guards expect it."""
    name, fields = TOOLS[payload["tool_name"]]
    given = payload["tool_input"]
    tool_input = {field: given[theirs] for field, theirs in fields.items() if theirs in given}
    if name == "Grep":
        tool_input["output_mode"] = "content"   # dsh's grep always prints the lines
    cwd = os.path.join(payload["cwd"], given.get("workdir") or "") if name == "Bash" else payload["cwd"]
    return dict(payload, tool_name=name, tool_input=tool_input, cwd=cwd)


def question(payload):
    """What the user has to agree to before this call, or None."""
    if payload["tool_name"] == GRAPH:
        return hook_run.CYPHER
    command = payload["tool_input"].get("command")
    return hook_run.consent(command) if payload["tool_name"] == "bash" and isinstance(command, str) else None


def judge(payload, env):
    """A denial by any guard comes first, then the question."""
    if payload["tool_name"] in TOOLS:
        scripts, timeout = SCRIPTS["PreToolUse"]
        refused = hook_run.guards([os.path.join(HERE, name) for name in scripts],
                                  json.dumps(translated(payload)).encode(), env, timeout)
        if refused:
            return {"deny": refused}
    ask = question(payload)
    return {"ask": ask} if ask else None


def become(env, stdin, *command):
    """Run a kit script in place of this process, so that ending one ends the other."""
    data = tempfile.TemporaryFile(buffering=0)
    data.write(stdin)
    data.seek(0)
    os.dup2(data.fileno(), 0)
    os.execve(sys.executable, [sys.executable, os.path.join(HERE, command[0]), *command[1:]], env)


def main():
    raw = sys.stdin.buffer.read()
    payload = json.loads(raw)
    if sys.argv[1] == "PreToolUse" and hook_run.needs_review(payload["tool_name"]):   # in any directory
        decision, reason = hook_run.review(payload, "dsh", payload.get("cwd") or "/")
        if decision == "deny":
            print(json.dumps({"deny": reason}, ensure_ascii=False))
        return
    # A dsh session may have no directory.
    root = payload.get("cwd") and codex_project.find(payload["cwd"], "dsh")
    if not root:
        return
    env = codex_project.session_env(root, "dsh")
    if payload.get("owner"):   # dsh's pid, for a session that may own Events
        env["DRSG_AGENT_SESSION"] = "%d:%s" % (payload["owner"], payload["session_id"])
        env["DRSG_EVENT_LANES"] = payload["lanes"]
    if sys.argv[1] == "Poll":
        become(env, raw, "event-poller.py")
    if sys.argv[1] == "Lanes":
        become(env, raw, "dsh-lanes.py", root)
    if sys.argv[1] == "Events":
        become(env, json.dumps(payload["request"]).encode() + b"\n", "mcp_events.py", root)
    if sys.argv[1] == "PreToolUse":
        verdict = judge(payload, env)
        if verdict:
            print(json.dumps(verdict, ensure_ascii=False))
        return
    if sys.argv[1] == "PostCompact":
        found = glob.glob(os.path.join(os.environ.get("DSH_HOME") or os.path.expanduser("~/.dsh"), "sessions", "*",
                                       glob.escape(payload["session_id"]), "session.*.jsonl*"))
        raw = json.dumps(dict(payload, transcript_path=max(found, default=None))).encode()
    if sys.argv[1] == "Ended":
        env["DRSG_L3_CHAT"] = ""   # it would read the record after this process is gone
    if "events" in payload:
        record = tempfile.TemporaryFile("w+", encoding="utf-8")   # open as long as this process, and no name on disk
        record.writelines(json.dumps(row, ensure_ascii=False) + "\n" for row in dsh_transcript.rows(payload.pop("events")))
        record.flush()
        raw = json.dumps(dict(payload, transcript_path="/proc/%d/fd/%d" % (os.getpid(), record.fileno()))).encode()
    scripts, timeout = SCRIPTS[sys.argv[1]]
    outputs = hook_run.run([os.path.join(HERE, name) for name in scripts], raw, env, timeout)
    if sys.argv[1] == "PreCompact":   # plain text, for the summary's prompt
        if outputs and outputs[0].strip():
            print(json.dumps({"context": outputs[0].strip()}, ensure_ascii=False))
        return
    for output in hook_run.joined([output for output in outputs if output.strip()]):
        answer = json.loads(output)
        context = answer.get("hookSpecificOutput", {}).get("additionalContext")
        if answer.get("decision") == "block":
            print(json.dumps({"remind": REMINDER + answer["reason"]} if sys.argv[1] == "Stop" else {"stop": True}, ensure_ascii=False))
        elif context:
            title = {"title": answer["title"]} if answer.get("title") else {}
            print(json.dumps(dict(title, context=context), ensure_ascii=False))


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        # The plugin writes the exit code to its log; the session goes on.
        sys.exit("[drsg-dsh] %s" % type(exc).__name__)
