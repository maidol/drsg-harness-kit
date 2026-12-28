"""What a dsh session did, as the rows of a Claude Code transcript.

What the kit looks for in a session record is written down for Claude Code's
rows. dsh notes the same things as events of its own, so they are translated
here, once, as codex_transcript.py does for Codex.

A row's message id says which reply of the model it belongs to. dsh notes the
calls of a reply after the reply itself.
"""
import datetime
import glob
import json
import os
import re
import subprocess

# Messages that begin something new for the model; the others go with one of these.
PROMPTS = ("user", "drsg-harness-kit-wake")
NAMES = {"bash": "Bash", "read": "Read", "read_image": "Read", "write": "Write", "edit": "Edit", "apply_patch": "Edit"}
PATCHED = re.compile(r"^\*\*\* (?:Add|Update|Delete) File: (.+?)\s*$", re.M)
# dsh does not count a command that failed as an error of the tool.
FAILED = re.compile(r"\n\[(?:exit code: \d+|killed by signal: [^\]\n]+)\]\Z")
REFUSED = "Error: the user rejected tool "
DECLINED = "The user doesn't want to proceed with this tool use."   # as Claude Code says it
# Records are compressed, which Python reads from 3.14 on; dsh needs node anyway. The last
# part of a record that is being written may be cut off.
UNPACK = ("const {createReadStream} = require('fs'), {createZstdDecompress} = require('zlib');"
          "createReadStream(process.argv[1]).pipe(createZstdDecompress()).on('error', () => {}).pipe(process.stdout)")


def text_of(content):
    return "\n".join(part["text"] for part in content or [] if part.get("type") == "text")


def call(data):
    name = NAMES.get(data["name"], data["name"])
    try:
        given = json.loads(data.get("arguments") or "{}")
    except ValueError:
        given = {}
    if data["name"] == "apply_patch":
        given = {"reads": PATCHED.findall(str(given.get("input")))}   # one call, any number of files
    return {"type": "tool_use", "id": data["callId"], "name": name, "input": given if isinstance(given, dict) else {}}


def result(message):
    text = text_of(message["content"])
    refused = message["isError"] and text.startswith(REFUSED)
    return {"type": "tool_result", "tool_use_id": message["toolCallId"], "content": DECLINED if refused else text,
            "is_error": bool(message["isError"] or FAILED.search(text))}


def rows(events):
    """Claude Code rows for dsh's `events`, in order; the ones it has no row for are left out."""
    reply = None
    for event in events:
        kind, data, message = event["type"], event["data"], {}
        if kind == "user/message" and data["source"]["kind"] in PROMPTS:
            content = text_of(data["content"])
            # Only what the user typed is a text by itself: retro.py counts the time before it as waiting for them.
            content = content if data["source"]["kind"] == "user" else [{"type": "text", "text": content}]
        elif kind == "tool/result":
            content = [result(data["message"])]
        elif kind == "assistant/message":
            reply = data["message"]["id"]
            content = [{"type": "text", "text": text_of(data["message"].get("content"))}]
            used = data.get("usage")
            if used:
                message["usage"] = {"input_tokens": used["inputTokens"], "cache_read_input_tokens": used.get("cacheReadTokens") or 0,
                                    "output_tokens": used["outputTokens"]}
        elif kind == "tool/call":
            content = [call(data)]
        else:
            continue
        role = "assistant" if kind in ("assistant/message", "tool/call") else "user"
        if role == "assistant":
            message["id"] = reply
        row = {"type": role, "message": dict(message, role=role, content=content)}
        if event.get("time"):
            row["timestamp"] = datetime.datetime.fromtimestamp(event["time"] / 1000, datetime.timezone.utc).isoformat()
        yield row


def lines(path):
    """The entries of a session's file. The first one is about the session, the others are its events."""
    if path.endswith(".zstd"):
        text = subprocess.run(["node", "-e", UNPACK, path], stdout=subprocess.PIPE, check=True).stdout
    else:
        with open(path, "rb") as stream:
            text = stream.read()
    for line in text.splitlines():
        try:
            yield json.loads(line)
        except ValueError:
            continue


def read(path):
    """The rows of a session's file. A fork's begins with a copy of the other session, which is not its own work."""
    events = [entry for entry in lines(path) if "data" in entry]
    copied = [at for at, event in enumerate(events) if event["type"] == "session/end-seed" and event["data"].get("inherited")]
    return rows(events[copied[-1] + 1 if copied else 0:])


def about(path):
    """What the file says of the session: `cwd`, `origin` and more."""
    return next(lines(path), {})


def files():
    """One file of each session, the newest form where dsh has written it anew."""
    home = os.environ.get("DSH_HOME") or os.path.expanduser("~/.dsh")
    found = {}
    for path in sorted(glob.glob(os.path.join(home, "sessions", "*", "*", "session.*jsonl*"))):
        found[os.path.dirname(path)] = path
    return sorted(found.values())
