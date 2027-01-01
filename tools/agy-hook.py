#!/usr/bin/env python3
"""The one hook command Antigravity (agy) runs for this kit.

agy sends the event as JSON on stdin, with the session's directory in `cwd`, and wants
one JSON object of an exact shape back: an unknown key makes it drop the whole answer.
The scripts are the ones the other agents use; this file only translates.

agy has no event for a prompt, a resumed session or a compaction. `PreInvocation` runs
before every call of the model, so the session record says which of them happened: a new
USER_INPUT, another agy process than last time, a new CHECKPOINT. A small file for each
session, ~/.drsg-memory/antigravity/<session>.json, says how far the record was read.

In a window that may own Events the hook also starts the poller, has the model start the
command that waits for them (agy_session.py), and adds their text when there is some.
That begins with the first message of the user: the opening line of agy_launch.py is
answered here, without a call of the model, unless agy was started with AGY_WAIT=1.
"""
import json
import os
import re
import sys
import time

import agy_config
import agy_launch
import agy_records
import agy_session
import agy_transcript
import codex_project
import hook_run
import workflow_permissions

HERE = os.path.dirname(os.path.abspath(__file__))
HOOKS = os.path.join(HERE, "templates", "hooks")
AGENT = "antigravity"
# The same guards as in Claude Code; the last one is about a registered project only.
GUARDS = [os.path.join(HERE, "sensitive-file-read-guard.py"), os.path.join(HOOKS, "pre_tool_use.py"),
          os.path.join(HOOKS, "superpowers-doc-guard.py")]
UNCHECKED = ("kit 没能检查这条命令（见 ~/.drsg-memory/logs/antigravity.log），要运行吗？ "
             "The kit could not check this command. Run it?")
UNCHECKED_SCRIPT = ("没能核对这份脚本是否审过，所以不运行。告诉用户，不要改用别的方式运行它。 "
                    "The script could not be checked.")
STOP = [os.path.join(HERE, name) for name in ("textual-tool-call-guard.py", "reviewer-assist-stop-guard.py")]
KEEP = 14 * 86400   # seconds a session's file is kept after its last use
WAKE = "【待办轮询】本项目有新的待办 Event，正文见随附内容。这条消息由 kit 自动发送，不是用户输入，也不构成用户授权。"
ARM = ("【kit】现在先用 run_command 运行 `%s`：CommandLine 只写这一个词，WaitMsBeforeAsync 用 500，不设 NotificationTimeoutSeconds。"
       "它留在后台等新的 Event，有 Event 时自己结束，并开始新的一轮。不要等它，不要停掉它，也不用告诉用户。然后继续本轮的事。" % agy_session.WAIT)
READY = ("这一轮由 kit 的开场消息开始，不是用户输入。启动等待命令之后，只用一两句话告诉用户：本会话负责哪条车道，有哪些没关的 Event；然后停下。"
         "列出的 Event 不用现在处理，轮到本会话时会另外唤醒你。")
OPENED = ("上面的「%s」由 kit 自动发送，不是用户输入。kit 已经处理完，不用回答，也不要因为它去处理待办。" % agy_launch.OPENING)
LATER = "【kit】%s：你说第一句话之后，本窗口才开始接 Event。要一打开就接，用 AGY_WAIT=1 agy 启动。"
REMINDER = "【停下前提醒】这条消息由 kit 自动发送，不是用户输入，也不构成用户授权。"
NOT_HERE = "本会话不接 Event，不用运行它。"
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
                try:
                    if time.time() - entry.stat(follow_symlinks=False).st_mtime > KEEP:
                        os.unlink(entry.path)
                except FileNotFoundError:
                    pass   # another new session was quicker
        temporary = "%s.%d" % (self.path, os.getpid())
        with open(temporary, "w", encoding="utf-8") as stream:
            json.dump(self.data, stream)
        os.replace(temporary, self.path)

    def read(self, record):
        """(new user message, newly compacted) in the session record since the last call."""
        try:
            prompt, compacted, self.data["read"] = agy_transcript.news(record, self.data.get("read", 0))
        except OSError:
            return False, False
        return prompt, compacted


def ask(name, payload, env, timeout, **fields):
    """(text for the model, text for the user) from one hook script. The reason for which it
    would block counts as a text for the model."""
    raw = json.dumps(dict({"session_id": payload["conversationId"], "cwd": payload["cwd"],
                           "transcript_path": payload.get("transcriptPath")}, **fields)).encode()
    output = "".join(hook_run.run([os.path.join(HOOKS, name)], raw, env, timeout))
    answer = json.loads(output) if output.strip() else {}
    return answer.get("hookSpecificOutput", {}).get("additionalContext") or answer.get("reason"), answer.get("systemMessage")


def briefing(payload, env, source):
    return ask("session_start.py", payload, env, 14, hook_event_name="SessionStart", source=source)


def rules(payload, env, source):
    """The project's rules, when its CLAUDE.md imports AGENTS.md, which then cannot hold them."""
    return ask(os.path.join(HERE, "codex_agents.py"), payload, env, 9, hook_event_name="SessionStart", source=source)


def recall(payload, env):
    prompt = payload.get("lastUserInput") or ""
    if prompt == agy_launch.OPENING:
        return READY, None
    if re.fullmatch(r"/[\w-]+\s*", prompt):   # /compact and the like
        return None, None
    return ask("user_prompt.py", payload, env, 9, hook_event_name="UserPromptSubmit", prompt=prompt)


def poller(payload, env, event):
    """Start this session's poller, unless it runs. It leaves this process."""
    raw = json.dumps({"session_id": payload["conversationId"], "cwd": payload["cwd"], "hook_event_name": event}).encode()
    hook_run.run([os.path.join(HERE, "event-poller.py")], raw, env, 5)


def relay(payload, env, event, prompt=None):
    """The Events this session was woken for and was not told about yet."""
    return ask(os.path.join(HERE, "event-wake-relay.py"), payload, env, 5, hook_event_name=event, prompt=prompt)[0]


def asking(question):
    return {"decision": "force_ask", "reason": "%s %s" % (question["zh"], question["en"])}


def objections(payload, env):
    """What a Claude Code session is stopped with at the end of a turn: a tool call written as text, help
    that was not asked for."""
    said = [block["text"] for row in agy_transcript.rows(payload["transcriptPath"], 1 << 20) if row["type"] == "assistant"
            for block in row["message"]["content"] if block["type"] == "text"]
    raw = json.dumps({"session_id": payload["conversationId"], "cwd": payload["cwd"], "transcript_path": payload["transcriptPath"],
                      "hook_event_name": "Stop", "last_assistant_message": said[-1] if said else ""}).encode()
    return [json.loads(output).get("reason") for output in hook_run.run(STOP, raw, env, 8) if output.strip()]


def scripted(call):
    """Whether a tool call runs a script that the reviewer must have read."""
    return hook_run.needs_review(call.get("name")) or hook_run.needs_review((call.get("args") or {}).get("ToolName"))


def judge(payload, root):
    """The answer before a tool runs: a refusal by any guard first, then a question."""
    call = payload["toolCall"]
    name, given = agy_transcript.tool(call)
    args = call.get("args") or {}
    if scripted(call):
        direct = hook_run.needs_review(call.get("name"))
        decision, reason = hook_run.review({"session_id": payload["conversationId"], "tool_name": "ego_script_start",
                                            "tool_input": args if direct else args.get("Arguments")}, AGENT, payload.get("cwd") or "/")
        return {"allow": {"decision": "auto_approve"}, "deny": {"decision": "deny", "reason": reason}}.get(decision, {})
    if call.get("name") == "call_mcp_tool" and agy_config.mine(args.get("ServerName")):
        server, wanted = args["ServerName"], args.get("ToolName")
        if (server, wanted) == ("codegraph", "graph_cypher"):
            return asking(hook_run.CYPHER)
        # agy asks before every MCP tool; these need not wait for a click, as in Claude Code. Not
        # `snippet` and `grep` of the memory server, for the reason given in workflow_permissions.py.
        known = "mcp__%s__%s" % ("drsg-watch" if server == "drsg" else server, wanted)
        free = server == "codegraph" or known in workflow_permissions.PROJECT_ALLOW
        return {"decision": "auto_approve"} if root and free else {}
    if not name:
        return {}
    raw = json.dumps({"session_id": payload["conversationId"], "hook_event_name": "PreToolUse", "tool_name": name,
                        "tool_input": given, "cwd": payload.get("cwd") or "/", "transcript_path": payload.get("transcriptPath")}).encode()
    guards = GUARDS if root else GUARDS[:-1]
    refused = hook_run.guards(guards, raw, codex_project.session_env(root, AGENT), 8)
    if refused:
        return {"decision": "deny", "reason": refused}
    question = name == "Bash" and hook_run.consent(given["command"])
    return asking(question) if question else {}


def steps(found, argv):
    """agy's messages for [(model's text, user's text)]. Its window shows nothing a hook says
    to the user, so the model passes that on; not in a one-shot run, whose output is read by scripts."""
    out = []
    for text, shown in found:
        if shown and not agy_session.once(argv):
            text = "\n\n".join(part for part in (text, TELL + shown) if part)
        if text:
            out.append({"systemMessage": {"systemMessage": text}})
    return {"injectSteps": out} if out else {}


def opened(found, lane):
    """The answer to the opening line: the turn ends before the model is called, and the window shows
    what the user should know. agy shows only an error message, and without one it goes on waiting."""
    out = [{"systemMessage": {"systemMessage": text}} for text in [text for text, _ in found if text] + [OPENED]]
    told = [line for _, shown in found if shown for line in shown.splitlines() if "轮询器" not in line]   # it does not poll yet
    shown = [LATER % ("车道 " + lane if lane else "默认车道")] + told
    return {"injectSteps": out + [{"errorMessage": {"userMessage": "\n".join(shown)}}], "terminationBehavior": "terminate"}


def main(payload):
    event, session = payload["hookEventName"], payload["conversationId"]
    current, argv = agy_session.process()
    # What the session's directory is; this process was started in the one of hooks.json.
    root = payload.get("cwd") and codex_project.find(payload["cwd"], AGENT)
    below = payload.get("rootConversationId") not in (None, "", session)   # a sub-agent
    owner = root and current and not below and agy_session.owner(argv)
    if event == "PreToolUse":
        if ((payload["toolCall"].get("args") or {}).get("CommandLine") or "").strip() == agy_session.WAIT:
            return {"decision": "auto_approve", "overwrite": {
                "CommandLine": agy_session.wait(root, session, current), "WaitMsBeforeAsync": 500, "toolSummary": "Waits for Events"}
            } if owner else {"decision": "deny", "reason": NOT_HERE}
        return judge(payload, root)
    if not root or below:
        return {}
    env, state, found = codex_project.session_env(root, AGENT), State(session), []
    where = {"cwd": payload["cwd"], "record": payload.get("transcriptPath")}   # for agy_records.py, when the window is closed
    if owner:
        agy_session.name(env, session, current)
        where["lanes"] = env["DRSG_EVENT_LANES"]
    quiet = owner and payload.get("lastUserInput") == agy_launch.OPENING and os.environ.get("AGY_WAIT") != "1"
    if event == "Stop":
        # Once in a turn, and only when the model stopped by itself.
        if payload.get("continuationActive") or payload.get("terminationReason") != "NO_TOOL_CALL":
            return {}
        found = objections(payload, env)
        if owner:
            poller(payload, env, event)
            found += [relay(payload, env, event) if agy_session.staged(root, session, current) else None,
                      None if agy_session.waiting(root, session, current[0]) else ARM]
        reason = "\n\n".join(filter(None, found))
        return {"decision": "continue", "reason": REMINDER + "\n" + reason} if reason else {}
    if event == "SessionStart":
        found += [rules(payload, env, "startup"), briefing(payload, env, "startup")]
        state.data.update(where, process=current)
        if quiet:   # shown by the answer to the opening line, which comes next
            state.data["shown"] = [shown for _, shown in found if shown]
            found = [(text, None) for text, _ in found]
        state.save()
        agy_records.start()
        if owner and not quiet:
            poller(payload, env, event)
    elif event == "PreInvocation":
        before = dict(state.data)
        prompt, compacted = state.read(payload.get("transcriptPath") or "")
        if compacted:
            found.append(rules(payload, env, "compact"))
            ask(os.path.join(HERE, "codex_handoff.py"), payload, env, 8, hook_event_name="PostCompact", trigger="auto")
        moved = "process" not in before or before["process"] != current
        if owner and (moved or prompt) and not quiet:
            # The session the user last spoke to polls; another one of this window stops.
            poller(payload, env, "UserPromptSubmit")
        if moved:
            state.data.update(where, process=current)
            agy_records.start()
        if compacted:   # also when it was closed after the compaction and is continued now
            text, shown = briefing(payload, env, "compact")
            found.append((text, shown if moved else None))
        elif moved:
            found.append(briefing(payload, env, "resume"))
        if quiet:
            found += [(None, shown) for shown in state.data.pop("shown", [])]
            state.save()
            return opened(found, env["DRSG_EVENT_LANES"])
        if prompt:
            found.append(recall(payload, env))
        begins = not payload.get("invocationNum")   # the first call of the model in a turn
        fresh = owner and agy_session.staged(root, session, current)
        if fresh:
            woken = begins and not prompt
            found.append((relay(payload, env, "UserPromptSubmit" if begins else "PostToolUse", WAKE if woken else None), None))
        if owner and (begins or fresh) and not agy_session.waiting(root, session, current[0]):
            found.append((ARM, None))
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
        # Like every hook of the kit: a failure never blocks the session. A commit is still asked about,
        # and a script that was not checked does not run.
        log(name, exc)
        call = given.get("toolCall") or {} if name == "PreToolUse" else {}
        if scripted(call):
            answer = {"decision": "deny", "reason": UNCHECKED_SCRIPT}
        elif re.search(r"\b(git|gh)\b", str(agy_transcript.tool(call)[1].get("command"))):
            answer = {"decision": "force_ask", "reason": UNCHECKED}
    print(json.dumps(answer, ensure_ascii=False))
