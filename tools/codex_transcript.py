"""A Codex session record as the rows of a Claude Code transcript.

What the kit counts and quotes is worked out from Claude Code's rows. Codex
writes other ones, so they are translated here, once, and nothing after this
needs to know the difference. Codex notes each finished command, file change
and MCP call in an `item_completed` row, also those one script made together,
so tool use is read from there and not from what the model sent. What it sent
counts as a call only when no such row came of it.

One reply of the model is one message id, as in Claude Code. A reply begins
with the first thing the model says after a usage row or a user message; the
usage row that ends it comes later, so its rows are held back until then.
"""
import datetime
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


def stamp(milliseconds):
    return datetime.datetime.fromtimestamp(milliseconds / 1000, datetime.timezone.utc).isoformat()


class Replies:
    """Gives rows a time and the assistant's rows the id and usage of their reply."""

    def __init__(self):
        self.count, self.open, self.held = 0, False, []
        self.sent, self.noted, self.items = {}, set(), 0   # calls without output yet; item ids; how many

    def begin(self, when):
        if self.open:
            return []
        done, self.held = self.held, []
        self.count, self.open = self.count + 1, True
        # Without content: it says when the reply began, before any of its commands ran.
        self.held.append(dict(self.named(assistant()), timestamp=when))
        return done

    def named(self, row):
        if row["type"] == "assistant":
            row["message"]["id"] = "reply-%d" % self.count
        return row

    def end(self, usage=None):
        """The rows held back, with the token counts in Claude Code's sense:
        there `input_tokens` leaves out what came from the cache."""
        done, self.held, self.open = self.held, [], False
        if usage and done:
            cached = usage.get("cached_input_tokens") or 0
            done[0]["message"]["usage"] = {"input_tokens": (usage.get("input_tokens") or 0) - cached,
                                           "cache_read_input_tokens": cached, "output_tokens": usage.get("output_tokens") or 0}
        return done

    def add(self, out, when, began=None):
        """`began`: when a call started, if that is known; `when` is when it ended."""
        out = [dict(self.named(row), timestamp=began or when if row["type"] == "assistant" else when) for row in out]
        if not self.open:
            return out
        self.held += out
        return []

    def take(self, record):
        kind, payload, when = record["type"], record.get("payload") or {}, record.get("timestamp")
        what = payload.get("type")
        if kind == "token_usage_record":
            return self.end(payload.get("usage"))
        if kind == "compacted" and payload.get("message"):
            return self.add([dict(user(SUMMARY_LEAD.sub("", payload["message"])), isCompactSummary=True)], when)
        if kind == "event_msg" and what == "item_completed":
            item = payload["item"]
            if item.get("type") == "UserMessage":
                return self.end() + self.add(item_rows(item), when)
            done = self.begin(when) if item.get("type") in ("Reasoning", "AgentMessage") else []
            if item.get("type") in ("CommandExecution", "FileChange", "McpToolCall"):
                self.items += 1
                self.noted.add(item.get("id"))
            began = payload.get("started_at_ms")
            return done + self.add(item_rows(item), when, stamp(began) if began else None)
        if kind == "response_item" and what in ("function_call", "custom_tool_call"):
            done = self.begin(when)
            name, key = payload.get("name"), payload.get("call_id")
            self.sent[key] = name, self.items, when
            if name != "update_plan":
                return done
            # Codex offers this tool to third-party models, not to OpenAI's.
            steps = [{"content": step["step"], "status": step["status"]} for step in json.loads(payload["arguments"])["plan"]]
            return done + self.add([assistant({"type": "tool_use", "id": key, "name": "TodoWrite", "input": {"todos": steps}})], when)
        if kind == "response_item" and what in ("function_call_output", "custom_tool_call_output"):
            key = payload.get("call_id")
            name, items, began = self.sent.pop(key, (None, 0, None))
            # A script's commands have ids of their own; any other call shares its item's.
            if name is None or (self.items > items if name == "exec" else key in self.noted):
                return []
            output = payload.get("output")
            output = output if isinstance(output, str) else text_of(output)
            used = call(name, {}, key, {"status": "failed" if output.startswith("Script failed") else "completed"}, output)
            return self.add(used[1:] if name == "update_plan" else used, when, began)
        return []


def rows(path, tail=TAIL):
    """Claude Code rows for the last `tail` bytes of the record. A line that cannot be
    read is skipped: Codex may be writing it, or may have changed its form."""
    replies = Replies()
    with open(path, "rb") as stream:
        size = stream.seek(0, os.SEEK_END)
        stream.seek(max(0, size - tail))
        if size > tail:
            stream.readline()
        for line in stream:
            try:
                out = replies.take(json.loads(line))
            except (ValueError, KeyError, TypeError, AttributeError):
                continue
            yield from out
    yield from replies.end()


def about(path):
    """What the record says of itself: `cwd`, `source` and more. {} when it cannot be read."""
    try:
        with open(path, encoding="utf-8") as stream:
            first = json.loads(stream.readline())
        return first["payload"] if first["type"] == "session_meta" else {}
    except (OSError, ValueError, KeyError, TypeError):
        return {}
