#!/usr/bin/env python3
"""The one hook command Antigravity (agy) runs for this kit.

agy sends the event as JSON on stdin, with the session's directory in `cwd`, and wants
one JSON object of an exact shape back: an unknown key makes it drop the whole answer.
The scripts are the ones the other agents use; this file only translates.

agy has no event for a prompt, a resumed session or a compaction. `PreInvocation` runs
before every call of the model, so the session record says which of them happened: a new
USER_INPUT, another agy process than last time, a new CHECKPOINT. A small file for each
session, ~/.drsg-memory/antigravity/<session>.json, says how far the record was read.
"""
import json
import os
import re
import sys
import time

import codex_project
import hook_run

HERE = os.path.dirname(os.path.abspath(__file__))
HOOKS = os.path.join(HERE, "templates", "hooks")
AGENT = "antigravity"
KEEP = 14 * 86400   # seconds a session's file is kept after its last use
TELL = "用户还没看到下面这段，请在这次回答的开头用一两句话转告：\n"


def log(event, exc):
    """One line for a failure: no command, no text."""
    try:
        path = os.path.join(codex_project.memory_dir(), "logs", AGENT + ".log")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "a", encoding="utf-8") as stream:
            stream.write("%s %s: %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), event, type(exc).__name__))
    except OSError:
        pass


def process():
    """([pid, start time], arguments) of the agy process this hook runs in; None and [] without one."""
    pid = os.getppid()
    while pid > 1:
        try:
            with open("/proc/%d/cmdline" % pid, "rb") as stream:
                argv = stream.read().decode("utf-8", "replace").split("\0")
            with open("/proc/%d/stat" % pid) as stream:
                fields = stream.read().rsplit(")", 1)[1].split()
        except (OSError, IndexError):
            break
        if os.path.basename(argv[0]) == "agy":
            return [pid, int(fields[19])], argv[1:]
        pid = int(fields[1])
    return None, []


class State:
    """What earlier hooks of this session saw."""

    def __init__(self, session):
        if not re.fullmatch(r"[\w-]+", session):
            raise ValueError("session id")
        self.path = os.path.join(codex_project.memory_dir(), AGENT, session + ".json")
        try:
            with open(self.path, encoding="utf-8") as stream:
                self.data = json.load(stream)
        except (OSError, ValueError):
            self.data = {}

    def save(self):
        directory = os.path.dirname(self.path)
        if not os.path.exists(self.path):
            os.makedirs(directory, exist_ok=True)
            for entry in os.scandir(directory):
                if time.time() - entry.stat().st_mtime > KEEP:
                    os.unlink(entry.path)
        temporary = "%s.%d" % (self.path, os.getpid())
        with open(temporary, "w", encoding="utf-8") as stream:
            json.dump(self.data, stream)
        os.replace(temporary, self.path)

    def read(self, record):
        """(new user message, newly compacted) in the session record since the last call."""
        prompt = compacted = False
        try:
            stream = open(record, "rb")
        except OSError:
            return prompt, compacted
        with stream:
            at = self.data.get("read", 0)
            stream.seek(at if at <= os.fstat(stream.fileno()).st_size else 0)
            for line in stream:
                if not line.endswith(b"\n"):
                    break   # being written
                self.data["read"] = stream.tell()
                if b'"USER_INPUT"' in line or b'"CHECKPOINT"' in line:
                    kind = json.loads(line).get("type")
                    prompt, compacted = prompt or kind == "USER_INPUT", compacted or kind == "CHECKPOINT"
        return prompt, compacted


def ask(name, payload, env, timeout, **fields):
    """(text for the model, text for the user) from one hook script."""
    raw = json.dumps(dict({"session_id": payload["conversationId"], "cwd": payload["cwd"],
                           "transcript_path": payload.get("transcriptPath")}, **fields)).encode()
    output = "".join(hook_run.run([os.path.join(HOOKS, name)], raw, env, timeout))
    answer = json.loads(output) if output.strip() else {}
    return answer.get("hookSpecificOutput", {}).get("additionalContext"), answer.get("systemMessage")


def briefing(payload, env, source):
    return ask("session_start.py", payload, env, 14, hook_event_name="SessionStart", source=source)


def recall(payload, env):
    prompt = payload.get("lastUserInput") or ""
    if re.fullmatch(r"/[\w-]+\s*", prompt):   # /compact and the like
        return None, None
    return ask("user_prompt.py", payload, env, 9, hook_event_name="UserPromptSubmit", prompt=prompt)


def steps(found, argv):
    """agy's messages for [(model's text, user's text)]. Its window shows nothing a hook says
    to the user, so the model passes that on; not in a one-shot run, whose output is read by scripts."""
    out = []
    for text, shown in found:
        if shown and not {"-p", "--print", "--prompt"} & set(argv):
            text = "\n\n".join(part for part in (text, TELL + shown) if part)
        if text:
            out.append({"systemMessage": {"systemMessage": text}})
    return {"injectSteps": out} if out else {}


def main(payload):
    event, session = payload["hookEventName"], payload["conversationId"]
    # What the session's directory is; this process was started in the one of hooks.json.
    root = payload.get("cwd") and codex_project.find(payload["cwd"], AGENT)
    if not root or payload.get("rootConversationId") not in (None, "", session):   # a sub-agent
        return {}
    env, state, found = codex_project.session_env(root, AGENT), State(session), []
    current, argv = process()
    if event == "SessionStart":
        found.append(briefing(payload, env, "startup"))
        state.data["process"] = current
        state.save()
    elif event == "PreInvocation":
        before = dict(state.data)
        prompt, compacted = state.read(payload.get("transcriptPath") or "")
        if "process" not in before or before["process"] != current:
            state.data["process"] = current
            found.append(briefing(payload, env, "resume"))
        elif compacted:
            found.append((briefing(payload, env, "compact")[0], None))
        if prompt:
            found.append(recall(payload, env))
        if state.data != before:
            state.save()
    return steps(found, argv)


if __name__ == "__main__":
    answer, name = {}, "?"
    try:
        given = json.loads(sys.stdin.buffer.read())
        name = str(given.get("hookEventName"))
        answer = main(given)
    except Exception as exc:
        # Like every hook of the kit: a failure never blocks the session.
        log(name, exc)
    print(json.dumps(answer, ensure_ascii=False))
