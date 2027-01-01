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
import hook_run

HERE = os.path.dirname(os.path.abspath(__file__))
HOOKS = os.path.join(HERE, "templates", "hooks")
POLLER = (os.path.join(HERE, "event-poller.py"), True, None)
RELAY = (os.path.join(HERE, "event-wake-relay.py"), True, None)
ENDING = (os.path.join(HOOKS, "session_end.py"), True, None)
GRAPH = (os.path.join(HERE, "codex_graph.py"), True, None)
# event -> (script, needs a registered project, tools it judges)
SCRIPTS = {
    "SessionStart": [(os.path.join(HERE, "codex_agents.py"), True, None),
                     (os.path.join(HOOKS, "session_start.py"), True, None), POLLER, GRAPH],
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


def reviewed(event, payload):
    """Before a script runs. Codex refuses at PreToolUse; only PermissionRequest can spare the user the question."""
    if event not in ("PreToolUse", "PermissionRequest"):
        return
    decision, reason = hook_run.review(payload, "codex", os.getcwd())
    if event == "PreToolUse" and decision == "deny":
        answer = {"permissionDecision": "deny", "permissionDecisionReason": reason}
    elif event == "PermissionRequest" and decision:
        answer = {"decision": {"behavior": "allow"} if decision == "allow" else {"behavior": "deny", "message": reason}}
    else:
        return
    print(json.dumps({"hookSpecificOutput": dict({"hookEventName": event}, **answer)}, ensure_ascii=False))


def main():
    event = sys.argv[1] if len(sys.argv) > 1 else ""
    raw = sys.stdin.buffer.read()
    payload = json.loads(raw)
    tool = payload.get("tool_name")
    if hook_run.needs_review(tool):
        reviewed(event, payload)
        return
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
    begins = payload.get("source") in ("startup", "resume")      # not after /clear or a compaction
    scripts = [script for script, needs_project, tools in SCRIPTS.get(event, [])
               if (root or not needs_project) and (tools is None or tool in tools)
               # A sub-agent carries its parent's session id: Events are not for it, nor is the end its
               # parent's; the parent has started the code graph.
               and not (payload.get("agent_id") and (script, needs_project, tools) in (POLLER, RELAY, ENDING, GRAPH))
               and (begins or (script, needs_project, tools) != GRAPH)]
    outputs = hook_run.run(scripts, raw, env, TIMEOUT.get(event, 8))
    if event == "PreToolUse":
        # One guard may rewrite the command; a denial by any other comes first.
        outputs = ([output for output in outputs if judged(output, "deny", "permissionDecisionReason")]
                   or [output for output in outputs if judged(output, "allow", "updatedInput")])
    else:
        outputs = hook_run.joined([output for output in outputs if output.strip()])
    if outputs:
        sys.stdout.write(outputs[0])


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        # Like every hook of the kit: a failure never blocks the session.
        print("[drsg-codex] %s" % type(exc).__name__, file=sys.stderr)
