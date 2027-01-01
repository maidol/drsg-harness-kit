"""What an Antigravity (agy) session did, as the rows of a Claude Code transcript.

What the kit looks for in a session record is written down for Claude Code's rows. agy
writes one line per step into transcript.jsonl, so they are translated here, once, as
codex_transcript.py does for Codex.

A result does not name its call: results follow the reply that made the calls, in the
order of the calls. A command that stays in the background has one that says so.

A step has the time it began at. Claude Code's rows have the time they were finished at: a
result says when that was, and a reply with calls was finished when the first of them
began. For the last reply of a turn it is not known; it keeps the time it began at.
"""
import json
import os
import re
import sqlite3
import urllib.parse

from codex_transcript import DECLINED, TAIL, assistant, user

TYPED = re.compile(r"\A<USER_REQUEST>\n?(.*?)\n?</USER_REQUEST>", re.S)
TIMES = re.compile(r"\A(?:Created At: .*\n)?(?:Completed At: (\S+)\n)?")


def tool(call):
    """(the name Claude Code has for it, its arguments) of a tool call. By its arguments, because
    agy's tool names differ between versions and models."""
    args = call.get("args") or {}
    if isinstance(args.get("CommandLine"), str):
        return "Bash", {"command": args["CommandLine"]}
    if isinstance(args.get("Path"), str):
        return "Write" if {"Content", "Edits", "Target", "Replacement"} & set(args) else "Read", {"file_path": args["Path"]}
    if isinstance(args.get("ToolName"), str):
        given = args.get("Arguments")
        return "mcp__%s__%s" % (args.get("ServerName"), args["ToolName"]), given if isinstance(given, dict) else {}
    return None, args


def result(step, key):
    text, error = TIMES.sub("", step.get("content") or ""), str(step.get("error") or "")
    refused = step["status"] == "CANCELED" or "user denied permission" in error
    failed = refused or step["status"] in ("ERROR", "INVALID") or bool(step.get("exit_code"))
    return user([{"type": "tool_result", "tool_use_id": key, "content": DECLINED if refused else error or text, "is_error": failed}])


def convert(step, calls):
    """The row for one step, or None; `calls` are the ids of the calls without a result."""
    kind, content = step["type"], step.get("content") or ""
    if kind == "USER_INPUT":
        typed = TYPED.match(content)
        return user(typed.group(1) if typed else content)
    if kind == "CHECKPOINT":
        return dict(user(content), isCompactSummary=True)
    if kind == "PLANNER_RESPONSE":
        blocks = [{"type": "text", "text": content}] if content else []
        calls.clear()
        for call in step.get("tool_calls") or ():
            name, given = tool(call)
            calls.append("%s-%d" % (step["step_index"], len(calls)))
            blocks.append({"type": "tool_use", "id": calls[-1], "name": name or call["name"], "input": given})
        row = assistant(*blocks)
        row["message"].update(id="step-%s" % step["step_index"], usage={
            "input_tokens": step.get("input_tokens") or 0, "cache_read_input_tokens": step.get("cache_read_tokens") or 0,
            "output_tokens": step.get("output_tokens") or 0})
        return row
    if step["source"] == "MODEL":
        return result(step, calls.pop(0)) if calls else None
    # A command ended or a hook made it go on: a new beginning that nobody typed. What hooks add on the way is none.
    return user([{"type": "text", "text": content}]) if step["source"] == "SYSTEM" else None


def rows(path, tail=TAIL):
    """Claude Code rows for the last `tail` bytes of the record. A line that cannot be read is
    skipped: agy may be writing it, or may have changed its form."""
    full = os.path.join(os.path.dirname(path), "transcript_full.jsonl")   # beside the one hooks are told of; long arguments are whole
    calls, reply = [], None
    with open(full if os.path.exists(full) else path, "rb") as stream:
        size = stream.seek(0, os.SEEK_END)
        stream.seek(max(0, size - tail))
        if size > tail:
            stream.readline()
        for line in stream:
            try:
                step = json.loads(line)
                row, when = convert(step, calls), step["created_at"]
            except (ValueError, KeyError, TypeError, AttributeError):
                continue
            if not row:
                continue
            result_of = step["source"] == "MODEL" and row["type"] == "user"
            if reply:
                yield dict(reply, timestamp=when) if result_of else reply
            if result_of:
                when = TIMES.match(step.get("content") or "").group(1) or when
            row, reply = dict(row, timestamp=when), None
            if row["type"] == "assistant":
                reply = row
            else:
                yield row
    if reply:
        yield reply


def news(path, at):
    """(whether the user typed something, whether it was compacted, where it ends) in the record from byte `at` on."""
    prompt = compacted = False
    with open(path, "rb") as stream:
        stream.seek(at if at <= os.fstat(stream.fileno()).st_size else 0)
        for line in stream:
            if not line.endswith(b"\n"):
                break   # being written
            at = stream.tell()
            if b'"USER_INPUT"' in line or b'"CHECKPOINT"' in line:
                try:
                    kind = json.loads(line).get("type")
                except (ValueError, AttributeError):
                    continue
                prompt, compacted = prompt or kind == "USER_INPUT", compacted or kind == "CHECKPOINT"
    return prompt, compacted, at


def sessions():
    """(record, directory, whether it is a sub-agent) of each session agy has a record of."""
    home = os.path.join(os.path.expanduser("~"), ".gemini", "antigravity-cli")
    known = sqlite3.connect("file:%s?mode=ro" % urllib.parse.quote(os.path.join(home, "conversation_summaries.db")), uri=True)
    try:
        found = known.execute("SELECT conversation_id, workspace_uris, parent_conversation_id FROM conversation_summaries").fetchall()
    finally:
        known.close()
    for session, places, parent in sorted(found):
        path = os.path.join(home, "brain", session, ".system_generated", "logs", "transcript.jsonl")
        places = json.loads(places or "[]")
        if places and os.path.exists(path):
            yield path, urllib.parse.unquote(urllib.parse.urlparse(places[0]).path), bool(parent)
