"""A Codex session record as the rows of a Claude Code transcript.

What the kit counts and quotes is worked out from Claude Code's rows. Codex
writes other ones, so they are translated here, once, and nothing after this
needs to know the difference. Codex notes each finished command, file change
and MCP call in an `item_completed` row, also those one script made together,
so tool use is read from there and not from what the model sent.
"""
import json
import os
import re

TAIL = 32 << 20   # bytes read from the end of a long record
# Before the summary of a model whose compaction Codex does itself.
SUMMARY_LEAD = re.compile(r"\AAnother language model started to solve this problem.*?own analysis:\s*", re.S)
# How Claude Code words a refusal by the user; session_end.py tells it from a failure by that.
DECLINED = "The user doesn't want to proceed with this tool use."


def text_of(content):
    return "\n".join(part["text"] for part in content or [] if isinstance(part, dict) and isinstance(part.get("text"), str))


def assistant(*blocks):
    return {"type": "assistant", "message": {"role": "assistant", "content": list(blocks)}}


def user(content):
    return {"type": "user", "message": {"role": "user", "content": content}}


def call(name, arguments, key, item, output):
    """A tool call and its result. `status` also covers the exit code and an MCP error."""
    status = item.get("status")
    return [assistant({"type": "tool_use", "id": key, "name": name, "input": arguments}),
            user([{"type": "tool_result", "tool_use_id": key, "content": DECLINED if status == "declined" else output,
                   "is_error": status in ("failed", "declined")}])]


def item_rows(item):
    kind, key = item.get("type"), str(item.get("id"))
    if kind == "UserMessage":
        return [user(text_of(item.get("content")))]
    if kind == "AgentMessage":
        return [assistant({"type": "text", "text": text_of(item.get("content"))})]
    if kind == "CommandExecution" and item.get("source") != "user_shell":   # that one is the user's own `!`
        command = item.get("command") or [""]
        reads = [part["path"] for part in item.get("parsed_cmd") or [] if part.get("type") == "read" and part.get("path")]
        return call("Bash", {"command": command if isinstance(command, str) else command[-1], "reads": reads}, key, item,
                    item.get("aggregated_output") or "")
    if kind == "FileChange":
        return [row for number, (path, change) in enumerate((item.get("changes") or {}).items())
                for row in call("Write" if change.get("type") == "add" else "Edit", {"file_path": path},
                                "%s#%d" % (key, number), item, item.get("stderr") or "")]
    if kind == "McpToolCall":
        result = item.get("result") or {}
        return call("mcp__%s__%s" % (item.get("server"), item.get("tool")), item.get("arguments") or {}, key, item,
                    text_of(result.get("content")) or str(item.get("error") or ""))
    return []


def rows(path, tail=TAIL):
    """Claude Code rows for the last `tail` bytes of the record. A line that cannot be
    read is skipped: Codex may be writing it, or may have changed its form."""
    with open(path, "rb") as stream:
        size = stream.seek(0, os.SEEK_END)
        stream.seek(max(0, size - tail))
        if size > tail:
            stream.readline()
        for line in stream:
            try:
                record = json.loads(line)
                payload, out = record.get("payload") or {}, []
                if record["type"] == "event_msg" and payload.get("type") == "item_completed":
                    out = item_rows(payload["item"])
                elif record["type"] == "response_item" and payload.get("name") == "update_plan":
                    # Codex offers this tool to third-party models, not to OpenAI's.
                    steps = [{"content": step["step"], "status": step["status"]} for step in json.loads(payload["arguments"])["plan"]]
                    out = [assistant({"type": "tool_use", "id": payload.get("call_id"), "name": "TodoWrite", "input": {"todos": steps}})]
                elif record["type"] == "compacted" and payload.get("message"):
                    out = [dict(user(SUMMARY_LEAD.sub("", payload["message"])), isCompactSummary=True)]
            except (ValueError, KeyError, TypeError, AttributeError):
                continue
            for row in out:
                yield dict(row, timestamp=record.get("timestamp"))
