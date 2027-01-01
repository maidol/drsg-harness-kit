#!/usr/bin/env python3
"""ego-script-guard.py — PreToolUse hook for ego_script_start, in every agent.

robotgo's ego_script_start runs a script with all the rights of the Windows account. Only a
script the reviewer has read may run: its SHA-256 must be in an Event that the reviewer project
named in ~/.drsg-memory/commit-auth.json sent to this project (`scripts` of event_post and
event_reply). That script runs without a question; any other is refused, and so is every script
when this cannot be checked. In the reviewer project itself this says nothing.

The memory daemon is the one of ~/.drsg-memory/env. The project's own .drsg/env is not read:
the session that is being checked can write it.
"""
import hashlib
import json
import os
import sys

TOOL = "ego_script_start"
ASK = ("把脚本写成文件，用 event_post 发给审核方项目（kind=handoff，attach 附上这个文件），然后停下等。"
       "收到带这份脚本的审核通过 Event 后，把文件全文一字不改地作为 source 传入。不要改用别的方式运行它。 "
       "Send the script to the reviewer project as an Event attachment and wait; then pass the approved file unchanged.")


def settings():
    """DRSG_* of the user's own env file, whatever this process was started with."""
    for name in ("DRSG_API", "DRSG_PLANE", "DRSG_TOKEN", "DRSG_HOST"):
        os.environ.pop(name, None)
    directory = os.environ.get("DRSG_MEM_DIR") or os.path.join(os.path.expanduser("~"), ".drsg-memory")
    with open(os.path.join(directory, "env"), encoding="utf-8") as stream:
        for line in stream:
            name, found, value = line.strip().partition("=")
            if found and name.startswith("DRSG_"):
                os.environ[name] = value.strip().strip("\"'")


def approved(digests, here, reviewer, events):
    """Whether the newest word of the reviewer on one of `digests` is an approval."""
    nodes = events.rpc("plane.cypher", {"plane": os.environ.get("DRSG_PLANE") or events.PLANE, "query": (
        "MATCH (p:Project)<-[:NOTIFY]-(e:Event) WHERE p.path = $path AND e.scripts_reviewed = $yes RETURN e"),
        "params": {"path": here, "yes": "yes"}}, os.environ["DRSG_TOKEN"], timeout=4).get("nodes", [])
    last = (0, False)
    for node in nodes:
        found = node["properties"]
        if events.canon_path(found["from_path"]) != reviewer:
            continue
        # Of the same second, the withdrawal counts.
        if digests & set(found.get("scripts_withdrawn") or ()):
            last = max(last, (found["created_at"] + 0.5, False))
        elif digests & set(found.get("scripts_approved") or ()):
            last = max(last, (found["created_at"], True))
    return last[1]


def judge(payload):
    """(decision, reason), or None when this is not for the guard to say."""
    source = (payload.get("tool_input") or {}).get("source")
    if not isinstance(source, str):
        return "deny", "%s 没有 source，没法核对。 No source to check." % TOOL
    settings()
    import mcp_events
    events = mcp_events.ev
    events.API = os.environ.get("DRSG_API") or events.API
    reviewer = mcp_events._configured_reviewer()
    here = events.address(os.environ.get("CLAUDE_PROJECT_DIR") or payload["cwd"])
    if here == reviewer:
        return None
    # A model often leaves out the newline at the end of the file.
    digests = {hashlib.sha256(text.encode("utf-8", "surrogatepass")).hexdigest() for text in (source, source + "\n")}
    if approved(digests, here, reviewer, events):
        return "allow", "审核方审过这份脚本。 The reviewer approved this script."
    return "deny", "审核方没有审过这份脚本，或者内容和审过的不一样（sha256 %s）。%s" % (
        hashlib.sha256(source.encode("utf-8", "surrogatepass")).hexdigest(), ASK)


def main():
    raw = sys.stdin.read()
    try:
        payload = json.loads(raw)
        if not str(payload.get("tool_name")).endswith(TOOL):
            return
        verdict = judge(payload)
    except Exception as exc:
        # Unlike the other hooks: what cannot be checked does not run.
        verdict = "deny", "没能核对这份脚本是否审过，所以不运行（%s）。告诉用户，不要改用别的方式运行它。 The script could not be checked." % (
            exc if type(exc) is ValueError else type(exc).__name__)
    if verdict:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": verdict[0],
                                                 "permissionDecisionReason": verdict[1]}}, ensure_ascii=False))


if __name__ == "__main__":
    main()
