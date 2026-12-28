#!/usr/bin/env python3
"""What dsh-plugin.mjs runs for an event of a dsh session: `dsh-hook.py <event>`.

The event comes on stdin, as Claude Code would send it, with the session's
directory in `cwd`. Prints {"context": text to add}, {"deny": reason},
{"ask": {language: question}} or nothing. Nothing runs outside the projects
`setup.sh --dsh` listed, and never a project's own scripts.
"""
import importlib.util
import json
import os
import re
import sys

import codex_project
import hook_run

HERE = os.path.dirname(os.path.abspath(__file__))
# event -> (scripts, seconds each may take); dsh-plugin.mjs waits a little longer
SCRIPTS = {"SessionStart": (("templates/hooks/session_start.py",), 14),
           "Rules": (("codex_agents.py",), 9),
           "UserPromptSubmit": (("templates/hooks/user_prompt.py",), 9),
           "PreToolUse": (("sensitive-file-read-guard.py", "templates/hooks/pre_tool_use.py",
                           "templates/hooks/superpowers-doc-guard.py"), 8)}
# dsh's tool -> (the name the guards know, their argument: dsh's)
TOOLS = {"bash": ("Bash", {"command": "command"}),
         "read": ("Read", {"file_path": "file_path"}),
         "read_image": ("Read", {"file_path": "file_path"}),
         "grep": ("Grep", {"path": "path", "glob": "include"}),
         "write": ("Write", {"file_path": "file_path"}),
         "edit": ("Edit", {"file_path": "file_path"}),
         "apply_patch": ("apply_patch", {"command": "input"})}
GRAPH = "mcp__codegraph__graph_cypher"
KINDS = ((r"\bgit\b[^\n;&|]*\bcommit\b", "commit", "提交"), (r"\bgit\b[^\n;&|]*\bpush\b", "push", "推送"),
         (r"\bgh\b[^\n;&|]*\bpr\b[^\n;&|]*\bcreate\b", "open a pull request", "开 PR"))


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
        return {"en": "This query can change the code graph. Run it?", "zh": "这条查询可以改动代码图，要运行吗？"}
    command = payload["tool_input"].get("command")
    if payload["tool_name"] != "bash" or not isinstance(command, str):
        return None
    spec = importlib.util.spec_from_file_location("commit_guard", os.path.join(HERE, "codex-commit-guard.py"))
    guard = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(guard)
    if not guard.denied(command, every=True):
        return None
    found = [kind for kind in KINDS if re.search(kind[0], command)] or KINDS
    return {"en": "The command will %s. Did you ask for this?" % ", ".join(kind[1] for kind in found),
            "zh": "这条命令会%s，是你要求的吗？" % "、".join(kind[2] for kind in found)}


def judge(payload, env):
    """A denial by any guard comes first, then the question."""
    if payload["tool_name"] in TOOLS:
        scripts, timeout = SCRIPTS["PreToolUse"]
        for output in hook_run.run([os.path.join(HERE, name) for name in scripts],
                                   json.dumps(translated(payload)).encode(), env, timeout):
            verdict = json.loads(output)["hookSpecificOutput"] if output.strip() else {}
            if verdict.get("permissionDecision") == "deny":
                return {"deny": verdict["permissionDecisionReason"]}
    ask = question(payload)
    return {"ask": ask} if ask else None


def main():
    raw = sys.stdin.buffer.read()
    payload = json.loads(raw)
    # A dsh session may have no directory.
    root = payload.get("cwd") and codex_project.find(payload["cwd"], "dsh")
    if not root:
        return
    env = codex_project.session_env(root, "dsh")
    if sys.argv[1] == "PreToolUse":
        verdict = judge(payload, env)
        if verdict:
            print(json.dumps(verdict, ensure_ascii=False))
        return
    scripts, timeout = SCRIPTS[sys.argv[1]]
    outputs = hook_run.run([os.path.join(HERE, name) for name in scripts], raw, env, timeout)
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
