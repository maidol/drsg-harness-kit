"""Run several hook scripts for one event and join what they say (codex-hook.py, dsh-hook.py, agy-hook.py)."""
import json
import subprocess
import sys


def run(scripts, raw, env, timeout):
    """What each script printed, in order; one that hangs or fails says nothing."""
    running = [subprocess.Popen([sys.executable, script], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
               for script in scripts]
    outputs = []
    for child in running:
        try:
            outputs.append(child.communicate(raw, timeout=timeout)[0].decode("utf-8", "replace"))
        except subprocess.TimeoutExpired:
            child.kill()
    return outputs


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
