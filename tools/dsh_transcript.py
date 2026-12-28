"""What a dsh session did, as the rows of a Claude Code transcript.

What the kit looks for in a session record is written down for Claude Code's
rows. dsh notes the same things as events of its own, so they are translated
here, once, as codex_transcript.py does for Codex.

A row's message id says which reply of the model it belongs to. dsh notes the
calls of a reply after the reply itself.
"""
# Messages that begin something new for the model; the others go with one of these.
PROMPTS = ("user", "drsg-harness-kit-wake")


def text_of(content):
    return "\n".join(part["text"] for part in content or [] if part.get("type") == "text")


def rows(events):
    """Claude Code rows for dsh's `events`, in order; the ones it has no row for are left out."""
    reply = None
    for event in events:
        kind, data = event["type"], event["data"]
        if kind == "user/message":
            row = {"type": "user", "message": {"role": "user", "content": text_of(data["content"])}}
            if data["source"]["kind"] not in PROMPTS:
                row["isMeta"] = True
            yield row
            continue
        if kind == "assistant/message":
            reply = data["message"]["id"]
            blocks = [{"type": "text", "text": text_of(data["message"]["content"])}]
        elif kind == "tool/call":
            blocks = [{"type": "tool_use", "id": data["callId"], "name": data["name"]}]
        else:
            continue
        yield {"type": "assistant", "message": {"role": "assistant", "id": reply, "content": blocks}}
