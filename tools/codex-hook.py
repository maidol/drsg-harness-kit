#!/usr/bin/env python3
"""The one hook command Codex runs for this kit: `codex-hook.py <event>`.

Codex trusts a hook by its definition, so the command never changes and an
upgrade needs no new review. Scripts run from this directory only, never from
a project's .claude/hooks: a user-level hook fires in every repository, and
running a cloned one's scripts would bypass Codex's own project trust.
"""
import json
import os
import subprocess
import sys

import codex_launch
import codex_project

HERE = os.path.dirname(os.path.abspath(__file__))
HOOKS = os.path.join(HERE, "templates", "hooks")
POLLER = (os.path.join(HERE, "event-poller.py"), True, None)
RELAY = (os.path.join(HERE, "event-wake-relay.py"), True, None)
ENDING = (os.path.join(HOOKS, "session_end.py"), True, None)
# event -> (script, needs a registered project, tools it judges)
SCRIPTS = {
    "SessionStart": [(os.path.join(HERE, "codex_agents.py"), True, None),
                     (os.path.join(HOOKS, "session_start.py"), True, None), POLLER],
    "UserPromptSubmit": [RELAY, (os.path.join(HOOKS, "user_prompt.py"), True, None), POLLER],
    "PostToolUse": [RELAY],
    # The poller first: of several objections Codex gets one, and an Event is told only once.
    "Stop": [POLLER, (os.path.join(HERE, "textual-tool-call-guard.py"), False, None),
             (os.path.join(HERE, "reviewer-assist-stop-guard.py"), False, None)],
    "SessionEnd": [POLLER, ENDING],
    "PostCompact": [(os.path.join(HERE, "codex_handoff.py"), True, None)],
    # Registered now, used later: every new event needs the user's trust again.
    "PreCompact": [],
    "PreToolUse": [
        (os.path.join(HERE, "sensitive-file-read-guard.py"), False, ("Bash",)),
        (os.path.join(HOOKS, "pre_tool_use.py"), False, ("Bash",)),
        (os.path.join(HERE, "codex-commit-guard.py"), False, ("Bash",)),
        (os.path.join(HOOKS, "superpowers-doc-guard.py"), True, ("Bash", "apply_patch")),
    ],
}
TIMEOUT = {"SessionStart": 14, "UserPromptSubmit": 9}   # others: 8


def judged(output, decision, field):
    try:
        verdict = json.loads(output)["hookSpecificOutput"]
        return verdict["permissionDecision"] == decision and field in verdict
    except (ValueError, KeyError, TypeError):
        return False


def joined(outputs):
    """Codex reads one JSON object: a verdict alone, otherwise all texts in one."""
    if len(outputs) < 2:
        return outputs
    found = [json.loads(output) for output in outputs]
    for output in found:
        if "decision" in output:
            return [json.dumps(output, ensure_ascii=False)]
    result = {}
    messages = [output["systemMessage"] for output in found if output.get("systemMessage")]
    contexts = [output["hookSpecificOutput"] for output in found
                if output.get("hookSpecificOutput", {}).get("additionalContext")]
    if messages:
        result["systemMessage"] = "\n".join(messages)
    if contexts:
        result["hookSpecificOutput"] = {
            "hookEventName": contexts[0]["hookEventName"],
            "additionalContext": "\n\n".join(context["additionalContext"] for context in contexts)}
    return [json.dumps(result, ensure_ascii=False)]


def main():
    event = sys.argv[1] if len(sys.argv) > 1 else ""
    raw = sys.stdin.buffer.read()
    payload = json.loads(raw)
    tool = payload.get("tool_name")
    # This process starts in the session's directory. The payload's cwd may be
    # one command's own working directory, so it does not name the project.
    root = codex_project.find(os.getcwd())
    env = codex_project.session_env(root)
    if event == "UserPromptSubmit" and payload.get("prompt") == codex_launch.OPENING:
        os.environ.update(env)
        if root:
            subprocess.run([sys.executable, POLLER[0]], input=raw, stdout=subprocess.DEVNULL, timeout=5)
        print(json.dumps({"decision": "block", "reason": codex_launch.ready(root, payload.get("session_id"))},
                         ensure_ascii=False))
        return
    running = [subprocess.Popen([sys.executable, script], stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, env=env)
               for script, needs_project, tools in SCRIPTS.get(event, [])
               if (root or not needs_project) and (tools is None or tool in tools)
               # A sub-agent carries its parent's session id: Events are not for it, nor is the end its parent's.
               and not (payload.get("agent_id") and (script, needs_project, tools) in (POLLER, RELAY, ENDING))]
    outputs = []
    for child in running:
        try:
            outputs.append(child.communicate(raw, timeout=TIMEOUT.get(event, 8))[0].decode("utf-8", "replace"))
        except subprocess.TimeoutExpired:
            child.kill()
    if event == "PreToolUse":
        # One guard may rewrite the command; a denial by any other comes first.
        outputs = ([output for output in outputs if judged(output, "deny", "permissionDecisionReason")]
                   or [output for output in outputs if judged(output, "allow", "updatedInput")])
    else:
        outputs = joined([output for output in outputs if output.strip()])
    if outputs:
        sys.stdout.write(outputs[0])


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        # Like every hook of the kit: a failure never blocks the session.
        print("[drsg-codex] %s" % type(exc).__name__, file=sys.stderr)
