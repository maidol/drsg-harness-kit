"""Run several hook scripts for one event and join what they say (codex-hook.py, dsh-hook.py, agy-hook.py)."""
import importlib.util
import json
import os
import re
import subprocess
import sys

KINDS = ((r"\bgit\b[^\n;&|]*\bcommit\b", "commit", "提交"), (r"\bgit\b[^\n;&|]*\bpush\b", "push", "推送"),
         (r"\bgh\b[^\n;&|]*\bpr\b[^\n;&|]*\bcreate\b", "open a pull request", "开 PR"))
CYPHER = {"en": "This query can change the code graph. Run it?", "zh": "这条查询可以改动代码图，要运行吗？"}


def run(scripts, raw, env, timeout):
    """What each script printed, in order. One that hangs or fails is left out: a guard that
    did not judge shows as fewer answers than scripts."""
    running = [subprocess.Popen([sys.executable, script], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
               for script in scripts]
    outputs = []
    for child in running:
        try:
            output = child.communicate(raw, timeout=timeout)[0].decode("utf-8", "replace")
            if output or not child.returncode:
                outputs.append(output)
        except subprocess.TimeoutExpired:
            child.kill()
    return outputs


def guards(scripts, raw, env, timeout):
    """The reason of the first guard that refuses, or None. Raises when one gave no judgement."""
    outputs = run(scripts, raw, env, timeout)
    for output in outputs:
        verdict = json.loads(output)["hookSpecificOutput"] if output.strip() else {}
        if verdict.get("permissionDecision") == "deny":
            return verdict["permissionDecisionReason"]
    if len(outputs) < len(scripts):
        raise RuntimeError("a guard failed or timed out")
    return None


def consent(command):
    """The question before a shell command that commits, pushes or opens a pull request, or None."""
    spec = importlib.util.spec_from_file_location(
        "commit_guard", os.path.join(os.path.dirname(os.path.abspath(__file__)), "codex-commit-guard.py"))
    guard = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(guard)
    if not guard.denied(command, every=True):
        return None
    found = [kind for kind in KINDS if re.search(kind[0], command)] or KINDS
    return {"en": "The command will %s. Did you ask for this?" % ", ".join(kind[1] for kind in found),
            "zh": "这条命令会%s，是你要求的吗？" % "、".join(kind[2] for kind in found)}


def joined(outputs):
    """One JSON object: a verdict alone, otherwise all texts in one."""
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
