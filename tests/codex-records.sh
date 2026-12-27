#!/usr/bin/env bash
# What the kit does with a Codex session record once the work is done: replies and
# their token counts, the session-end facts, L3, the two checks before stopping and
# the retrospective. The record is invented, in the form codex 0.180.0 writes; the
# expected numbers were counted by hand. The last line is "PASS n/n".
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
unset CODEX_HOME DRSG_MEM_DIR DRSG_HARNESS CLAUDE_SKILLS_DIR CLAUDE_CONFIG_DIR DRSG_STOP_TEXTUAL_TOOL_CALL_GUARD_DISABLED
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" RETRO="$HERE/../skills/agent-efficiency-retro" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import datetime, http.server, json, os, shutil, subprocess, sys, threading, time

T, TOOLS, RETRO = os.environ["T"], os.environ["TOOLS"], os.environ["RETRO"]
sys.path.insert(0, TOOLS)
total = good = 0


def check(name, got, want):
    global total, good
    total += 1
    good += got == want
    print("ok   " + name if got == want else "FAIL %s:\n  got  %r\n  want %r" % (name, got, want), flush=True)


def attempt(function, *args):
    try:
        return function(*args)
    except Exception as exc:
        return "%s: %s" % (type(exc).__name__, exc)


def at(second):
    return datetime.datetime.fromtimestamp(1798300000 + second, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")


def row(second, kind, **payload):
    return {"timestamp": at(second), "type": kind, "payload": payload}


def item(second, kind, key="i", began=None, **fields):
    extra = {} if began is None else {"started_at_ms": (1798300000 + began) * 1000}
    return row(second, "event_msg", type="item_completed", item=dict({"type": kind, "id": key}, **fields), **extra)


def said(second, text):
    return item(second, "UserMessage", content=[{"type": "text", "text": text}])


def answer(second, text):
    return item(second, "AgentMessage", content=[{"type": "Text", "text": text}])


def ran(second, key, command, code=0, output="", reads=(), began=None, status=None):
    return item(second, "CommandExecution", key, began, command=["/bin/bash", "-lc", command], source="unified_exec_startup", exit_code=code,
                parsed_cmd=[{"type": "read", "path": path} for path in reads], aggregated_output=output, status=status or ("failed" if code else "completed"))


def mcp(second, key, tool, output, failed=False, **arguments):
    return item(second, "McpToolCall", key, server="drsg-events", tool=tool, arguments=arguments, status="failed" if failed else "completed",
                result={"content": [{"type": "text", "text": output}], "isError": failed})


def sent(second, key, name="exec"):
    return row(second, "response_item", type="custom_tool_call" if name == "exec" else "function_call", name=name, call_id=key, input="", arguments="{}")


def output(second, key, text="Script completed\n", kind="custom"):
    text = [{"type": "input_text", "text": text}] if kind == "custom" else text
    return row(second, "response_item", type="custom_tool_call_output" if kind == "custom" else "function_call_output", call_id=key, output=text)


def usage(second, prompt, cached, out):
    return row(second, "token_usage_record", usage={"input_tokens": prompt, "cached_input_tokens": cached, "output_tokens": out})


def meta(cwd, source="cli"):
    return row(0, "session_meta", id="s", cwd=cwd, source=source)


def write(path, *rows):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as stream:
        stream.write("".join(json.dumps(each, ensure_ascii=False) + "\n" for each in rows))
    return path


P = T + "/proj"
# 6 calls in 4 of 6 replies, two of them with 2 calls; 2 failures, 1 refusal.
WORK = [
    meta(P), said(0, "do it"),
    item(3, "Reasoning"), sent(4, "x1"), ran(5, "exec-1", "cat a.md", reads=["/p/a.md"], began=4), usage(6, 1000, 950, 50),
    ran(30, "exec-2", "make all", 2, "make: x: No such file or directory", began=5), output(31, "x1"),
    item(33, "Reasoning"), sent(34, "x2"), usage(35, 2000, 1950, 60),
    item(36, "FileChange", "exec-3", changes={"/p/b.py": {"type": "update"}}, status="completed"), mcp(37, "exec-4", "event_reply", "refused", True), output(38, "x2"),
    sent(40, "c3", "sleep"), usage(41, 3000, 2950, 70), output(45, "c3", "slept", "function"),
    answer(47, "done"), usage(48, 4000, 3950, 80),
    said(648, "again"),
    sent(650, "x5"), usage(651, 5000, 4950, 90), ran(652, "exec-5", "git status", status="declined"), output(653, "x5"),
    answer(655, "stopped"), usage(656, 6000, 5950, 95)]


def convert(*rows):
    import codex_transcript
    return list(codex_transcript.rows(write(T + "/convert.jsonl", *rows)))


def replies(rows):
    """[id, usage, calls] of each reply, in order."""
    out = {}
    for each in rows:
        if each["type"] == "assistant":
            message = each["message"]
            entry = out.setdefault(message["id"], [message.get("usage"), []])
            entry[1] += [block["name"] for block in message["content"] if block["type"] == "tool_use"]
    return [[key] + value for key, value in out.items()]


def spent(fresh, cached, out):
    return {"input_tokens": fresh, "cache_read_input_tokens": cached, "output_tokens": out}


rows = attempt(convert, *WORK)
check("R1 replies, their tokens and calls", attempt(replies, rows), [
    ["reply-1", spent(50, 950, 50), ["Bash", "Bash"]], ["reply-2", spent(50, 1950, 60), ["Edit", "mcp__drsg-events__event_reply"]],
    ["reply-3", spent(50, 2950, 70), ["sleep"]], ["reply-4", spent(50, 3950, 80), []],
    ["reply-5", spent(50, 4950, 90), ["Bash"]], ["reply-6", spent(50, 5950, 95), []]])
check("R2 a call has the time it began, its result the time it ended", attempt(lambda: [
    [each["type"], each["timestamp"][11:19]] for each in rows
    if any(block.get("id", block.get("tool_use_id")) == "exec-2" for block in each["message"]["content"] if isinstance(block, dict))]),
    [["assistant", at(5)[11:19]], ["user", at(30)[11:19]]])


def names(*rows):
    return [[block["name"], None] if block["type"] == "tool_use" else block["is_error"]
            for each in convert(*rows) if isinstance(each["message"]["content"], list)
            for block in each["message"]["content"] if block["type"] in ("tool_use", "tool_result")]


check("R3 a script that ran nothing is one call", attempt(names, sent(1, "a"), usage(2, 1, 0, 1), output(3, "a")), [["exec", None], False])
check("R3 and one that broke is a failure", attempt(names, sent(1, "a"), usage(2, 1, 0, 1), output(3, "a", "Script failed\nx")), [["exec", None], True])
check("R3 a call with an item of its own is not counted twice", attempt(names, sent(1, "a", "exec_command"), usage(2, 1, 0, 1), ran(3, "a", "ls"),
      output(4, "a", "ok", "function")), [["Bash", None], False])
check("R4 a reply cut short by the user", [entry[::2] for entry in attempt(replies, attempt(convert, item(1, "Reasoning"), said(2, "stop"), answer(3, "ok"), usage(4, 1, 0, 1)))],
      [["reply-1", []], ["reply-2", []]])

# The hooks, against a memory daemon that only writes down what it is told
told = []


class Daemon(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        told.append(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
        body = json.dumps({"jsonrpc": "2.0", "id": 1, "result": {"nodes": [], "edges": [], "report": {}}}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Daemon)
threading.Thread(target=server.serve_forever, daemon=True).start()
MEM, HOME = T + "/mem", T + "/home"
for path in (P + "/.drsg", P + "/sub", MEM, HOME, T + "/reviewer"):
    os.makedirs(path)
json.dump({"projects": [P]}, open(MEM + "/codex.json", "w"))
json.dump({"reviewer": T + "/reviewer"}, open(MEM + "/commit-auth.json", "w"))
SETTINGS = "DRSG_TOKEN=" + "fake\nDRSG_API=http://127.0.0.1:%d/rpc\n" % server.server_port
open(P + "/.drsg/env", "w").write(SETTINGS)
ENV = {"PATH": os.environ["PATH"], "HOME": HOME, "DRSG_MEM_DIR": MEM, "PYTHONDONTWRITEBYTECODE": "1"}


def hook(event, cwd=P, **payload):
    del told[:]
    done = subprocess.run([sys.executable, TOOLS + "/codex-hook.py", event], cwd=cwd, env=ENV, text=True, capture_output=True,
                          input=json.dumps(dict({"session_id": "s1", "hook_event_name": event, "cwd": cwd}, **payload)))
    return done.stdout


def facts():
    found = [call["params"] for call in told if call["method"] == "node.update" and "ended_at" in call["params"].get("set", {})]
    return [[call["key"], {name: value for name, value in call["set"].items() if name != "ended_at"}] for call in found]


work = write(T + "/work.jsonl", *WORK)
check("E1 the end of a session says nothing", hook("SessionEnd", transcript_path=work), "")
check("E1 and leaves its facts in memory", facts(), [["s1", {
    "files_touched": "a.md×1,b.py×1", "commands_run": "cat a.md×1,make all×1,git status×1",
    "tool_calls": 6, "tool_errors": 2, "tool_rejected": 1, "tool_errors_top": "Bash×1,mcp__drsg-events__event_reply×1"}]])
log = P + "/.drsg/recall.jsonl"
check("E2 and the counts for each prompt", [[each[name] for name in ("session", "calls", "errors", "rejected")]
      for each in (map(json.loads, open(log)) if os.path.exists(log) else ()) if each["event"] == "tools"], [["s1", 5, 2, 0], ["s1", 1, 0, 1]])
hook("SessionEnd", transcript_path=work, agent_id="a")
check("E3 not at the end of a sub-agent", facts(), [])
hook("SessionEnd", transcript_path=T + "/gone")
check("E3 without a record only the time", facts(), [["s1", {}]])
open(P + "/.drsg/env", "a").write("DRSG_L3_CHAT=openai\n")
long = write(T + "/long.jsonl", *WORK, *[answer(700, "remember this %d " % number + "z" * 900) for number in range(50)])
hook("SessionEnd", transcript_path=long)
end = time.time() + 10
while time.time() < end and not any(call["method"] == "digest.run" for call in told):
    time.sleep(.05)
texts = [call["params"]["text"] for call in told if call["method"] == "digest.run"]
check("E4 L3 gets the end of the conversation", [text.count("ASSISTANT: remember this 49 ") for text in texts], [1])
end = time.time() + 5
while time.time() < end and not os.path.exists(P + "/.drsg/l3.log"):
    time.sleep(.05)
check("E4 its log is in the project", [os.path.exists(P + "/.drsg/l3.log"), os.path.exists(TOOLS + "/.drsg")], [True, False])
open(P + "/.drsg/env", "w").write(SETTINGS)


def stop(text, *before, **payload):
    path = write(T + "/stop.jsonl", meta(P), said(1, "go"), *before, answer(9, text))
    reason = hook("Stop", transcript_path=path, last_assistant_message=text, **payload)
    return json.loads(reason).get("reason", "")[:14] if reason.strip() else ""


CALL = '<mcp__drsg-events__event_list>{"limit": 1}</mcp__drsg-events__event_list>'
ASK, ASKED = "整包测试跑不了，需要审核方代跑。", mcp(5, "exec-1", "event_post", "posted", summary="请求协助：")
check("G1 a tool call written as text", stop(CALL), "你把工具调用写成了文本，没有")
check("G1 only once", stop(CALL, stop_hook_active=True), "")
check("G2 waiting for the reviewer without asking", stop(ASK), "你在等审核方协助，先用 ev")
check("G2 asked in this turn", stop(ASK, ASKED), "")
check("G2 asked in an earlier turn", stop(ASK, ASKED, said(6, "and now")), "你在等审核方协助，先用 ev")
check("G3 an ordinary answer", stop("done"), "")

# The retrospective
DAY = HOME + "/.codex/sessions/2026/12/27/"
write(DAY + "a.jsonl", *WORK)
write(DAY + "b.jsonl", meta(P + "/sub"), said(1, "x"), sent(2, "x1"), usage(3, 1, 0, 1), ran(4, "exec-1", "ls"), output(5, "x1"))
write(DAY + "c.jsonl", meta(P, {"subagent": {"thread_spawn": {}}}), said(1, "x"), sent(2, "x1"), usage(3, 1, 0, 1), ran(4, "exec-1", "ls"), output(5, "x1"))
write(DAY + "guardian.jsonl", meta(P, {"subagent": {"other": "guardian"}}), said(1, "x"), answer(2, "allow"))
write(DAY + "other.jsonl", meta(P + "-2"), said(1, "x"), ran(2, "exec-1", "ls"))
write(DAY + "broken.jsonl", ["x"])


def retro(script, *args):
    done = subprocess.run([sys.executable, script, "--agent", "codex", *args], env=ENV, text=True, capture_output=True)
    return done.stdout + done.stderr


WANT = ["# 范围 %s UTC，主会话文件 2，子代理文件 1" % " → ".join(at(second)[5:16].replace("T", " ") for second in (0, 656)),
        "主会话 7 次，子代理 1 次，合计 8", "分布: Bash 5, Edit 1, mcp__drsg-events__event_reply 1, sleep 1",
        "带工具的回复 6 次，其中一次发起多个调用的 2 次（33%）",
        "全部轮次 n=8，prompt 中位 2k，最大 6k；模型轮次累计 0 分",
        "被 Read 最多的文件: a.md×1", "git 只读检查: {'status': 1}", "子代理调度调用 0 次；代码图调用 0 次；Event 调用 1 次",
        "1 次，合计 10 分", "1 次；前几条:", "   make all"]
text = retro(RETRO + "/retro.py", "--project", P)
check("T1 the numbers of one project", [line for line in text.splitlines() if line in WANT or "Traceback" in line], WANT)
shutil.copytree(TOOLS, MEM + "/tools", ignore=shutil.ignore_patterns("__pycache__"))
os.makedirs(HOME + "/.claude/skills")
shutil.copytree(RETRO, HOME + "/.claude/skills/agent-efficiency-retro")
os.makedirs(HOME + "/.agents/skills")
os.symlink(HOME + "/.claude/skills/agent-efficiency-retro", HOME + "/.agents/skills/agent-efficiency-retro")
check("T2 the installed copy", retro(HOME + "/.agents/skills/agent-efficiency-retro/retro.py", "--project", P), text)
check("T3 a project without sessions", retro(RETRO + "/retro.py", "--project", T + "/none"), "没有匹配的 transcript：Codex 会话，项目 %s/none\n" % T)
os.environ["HOME"] = HOME
import codex_config
check("T4 Codex gets the skill", attempt(lambda: codex_config.skill_links().get(HOME + "/.agents/skills/agent-efficiency-retro")), HOME + "/.claude/skills/agent-efficiency-retro")
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
