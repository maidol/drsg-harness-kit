#!/usr/bin/env bash
# What the kit reads from the session records of Antigravity (agy): agy_transcript.py, the
# handoff after a compaction, the checks at the end of a turn, agy_records.py when a window
# is closed, and the retrospective. The steps have the form agy 1.6.7 writes. Processes
# named agy run the hooks; a memory daemon answers in the last parts only. The last line
# is "PASS n/n".
set -u
unset CLAUDE_CONFIG_DIR CLAUDE_PROJECT_DIR DRSG_MEM_DIR DRSG_HARNESS DRSG_EVENT_LANES DRSG_AGENT_SESSION CLAUDECODE EVENT_POLL_OWNER_PID XDG_DATA_HOME
unset DRSG_COMPACT_HANDOFF DRSG_COMPACT_HANDOFF_TTL_HOURS
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import glob, json, os, sqlite3, subprocess, sys, threading, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
P, OTHER, HOME, MEM = T + "/proj", T + "/reviewer", T + "/home", T + "/mem"
sys.path.insert(0, TOOLS)
os.environ["HOME"] = HOME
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


def put(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as stream:
        stream.write(text)


def git(*args):
    return subprocess.run(["git", "-C", P, *args], env=ENV, text=True, capture_output=True).stdout.strip()


# The steps of a session; `at` is the time in seconds
def step(at, kind, source="MODEL", status="DONE", **more):
    return dict({"source": source, "type": kind, "status": status, "created_at": "2026-12-31T%02d:%02d:%02dZ" % (at // 3600, at // 60 % 60, at % 60)}, **more)


def said(at, text):
    return step(at, "USER_INPUT", "USER_EXPLICIT", content="<USER_REQUEST>\n%s\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe time.\n</ADDITIONAL_METADATA>" % text)


def answer(at, text, tokens=(50, 0, 1), *calls):
    more = {"tool_calls": [{"name": name, "args": args} for name, args in calls]} if calls else {}
    return step(at, "PLANNER_RESPONSE", **dict({"content": text} if text else {}, input_tokens=tokens[0], cache_read_tokens=tokens[1], output_tokens=tokens[2], **more))


def result(at, text, status="DONE", **more):
    return step(at, "GENERIC", status=status, content="Created At: 2026-12-31T08:00:00+08:00\nCompleted At: 2026-12-31T08:%02d:%02d+08:00\n%s" % (
        (at + 1) // 60, (at + 1) % 60, text), **more)


def system(at, text, source="SYSTEM"):
    return step(at, "SYSTEM_MESSAGE", source, content=text)


def run(command):
    return "run_command", {"CommandLine": command, "WaitMsBeforeAsync": 5000}


WORK = [
    said(0, "do it"), system(0, "memory", "SYSTEM_SDK"),
    answer(6, "on it", (50, 950, 50), run("cat a.md"), ("read_file", {"Path": "/p/a.md"})), result(7, "Command exited with code 0.", exit_code=0), result(8, "hello"),
    answer(14, "", (50, 1950, 60), run("make all")), result(20, "make: x: No such file or directory", exit_code=2),
    answer(26, "", (50, 2950, 70), ("edit_file", {"Path": "/p/b.py", "Target": "a", "Replacement": "b"}), ("call_mcp_tool", {
        "ServerName": "drsg-events", "ToolName": "event_reply", "Arguments": {"summary": "x"}})), result(27, "ok"), result(28, "sent"),
    answer(34, "done", (50, 3950, 80)),
    said(634, "again"),
    answer(640, "", (50, 4950, 90), run("git status"), run("git push"), run("cat b")), result(641, "", "CANCELED"),
    result(642, "Error", "ERROR", error='permission check failed for command "git push": user denied permission to run command:\ngit push'),
    result(643, "Error", "ERROR", error="tool call denied by pre-tool hook: No."),
    answer(650, "", (50, 5950, 95), run("sleep 99")), result(651, "Tool is running as a background task", "RUNNING"),
    system(700, "Background task finished"), answer(702, "ended", (50, 6950, 96))]


def record(name, *steps, tail="", file="transcript_full.jsonl"):
    """The path hooks are told of. agy writes a second file beside it that has the arguments in full."""
    folder = HOME + "/.gemini/antigravity-cli/brain/%s/.system_generated/logs/" % name
    put(folder + "transcript.jsonl", "")
    put(folder + file, "".join(json.dumps(dict({"step_index": n}, **each), ensure_ascii=False) + "\n" for n, each in enumerate(steps)) + tail)
    return folder + "transcript.jsonl"


def rows(*steps, **options):
    import agy_transcript
    tail = options.pop("size", None)
    path = record("convert", *steps, **options)
    return list(agy_transcript.rows(path, tail) if tail else agy_transcript.rows(path))


def blocks(found, kind):
    return [block for row in found if isinstance(row["message"]["content"], list) for block in row["message"]["content"] if block["type"] == kind]


DECLINED = "The user doesn't want to proceed with this tool use."
found = attempt(rows, *WORK)
found = [] if isinstance(found, str) else found
check("A1 replies and their tokens", [[row["message"]["id"], row["message"]["usage"]] for row in found if "usage" in row["message"]],
      [["step-%d" % at, {"input_tokens": 50, "cache_read_input_tokens": n * 1000 - 50, "output_tokens": out}]
       for n, at, out in ((1, 2, 50), (2, 5, 60), (3, 7, 70), (4, 10, 80), (5, 12, 90), (6, 16, 95), (7, 19, 96))])
used = {block["id"]: (block["name"], block["input"]) for block in blocks(found, "tool_use")}
check("A2 calls have Claude Code's names, each has its result", [used[block["tool_use_id"]] + (block["content"], block["is_error"]) for block in blocks(found, "tool_result")], [
    ("Bash", {"command": "cat a.md"}, "Command exited with code 0.", False), ("Read", {"file_path": "/p/a.md"}, "hello", False),
    ("Bash", {"command": "make all"}, "make: x: No such file or directory", True), ("Write", {"file_path": "/p/b.py"}, "ok", False),
    ("mcp__drsg-events__event_reply", {"summary": "x"}, "sent", False),
    ("Bash", {"command": "git status"}, DECLINED, True), ("Bash", {"command": "git push"}, DECLINED, True),
    ("Bash", {"command": "cat b"}, "tool call denied by pre-tool hook: No.", True), ("Bash", {"command": "sleep 99"}, "Tool is running as a background task", False)])
check("A3 what the user typed is a text, the end of a command is not, what hooks add is left out", [
    row["message"]["content"] for row in found if row["type"] == "user" and not blocks([row], "tool_result")],
      ["do it", "again", [{"type": "text", "text": "Background task finished"}]])
check("A4 a reply ends when its first call begins, a result when the call is done", [[row["type"][0], row["timestamp"][11:]] for row in found[:6] + found[-2:]],
      [["u", "00:00:00Z"], ["a", "00:00:07Z"], ["u", "08:00:08+08:00"], ["u", "08:00:09+08:00"], ["a", "00:00:20Z"], ["u", "08:00:21+08:00"],
       ["u", "00:11:40Z"], ["a", "00:11:42Z"]])
check("A5 a summary", [[row.get("isCompactSummary"), row["message"]["content"]] for row in rows(step(1, "CHECKPOINT", "SYSTEM", content="# Resuming"))], [[True, "# Resuming"]])
check("A6 what it does not know, a line that is being written", [row["message"]["content"] for row in rows(
    {"type": "NEW"}, step(1, "GENERIC", content="no call"), step(1, "PLANNER_RESPONSE", tool_calls=[5]), said(2, "x"), tail='{"cut')], ["x"])
check("A6 a reply whose results are missing does not lend them to the next", [block["tool_use_id"] for block in blocks(rows(
    answer(1, "", (1, 0, 1), run("a"), run("b")), result(2, "a"), answer(3, "", (1, 0, 1), run("c")), result(4, "c")), "tool_result")], ["0-0", "2-0"])
check("A7 only the end of a long record", [row["message"]["content"] for row in rows(said(1, "first"), said(2, "x" * 900), said(3, "last"), size=400)], ["last"])
record("short", said(1, "x"), file="transcript.jsonl")
check("A9 what is new in a record: a line that cannot be read is passed over, one that is being written is not", attempt(lambda: __import__("agy_transcript").news(
    record("news", tail='{"CHECKPOINT" cut}\n{"type": "CHECKPOINT"}\n{"type": "USER_INPUT"}', file="transcript.jsonl"), 0)), (False, True, 42))
check("A8 without the second file", attempt(lambda: [row["message"]["content"] for row in __import__("agy_transcript").rows(
    HOME + "/.gemini/antigravity-cli/brain/short/.system_generated/logs/transcript.jsonl")]), ["x"])

# The hooks
ENV = {"PATH": os.environ["PATH"], "HOME": HOME, "DRSG_MEM_DIR": MEM, "PYTHONDONTWRITEBYTECODE": "1", "DRSG_API": "http://127.0.0.1:9/rpc", "EVENT_POLL_TICK": "1", "EVENT_POLL_INTERVAL": "1"}
put(MEM + "/antigravity.json", json.dumps({"projects": [P]}))
put(P + "/.drsg/env", "")
put(P + "/.gitignore", ".drsg\n")
os.makedirs(OTHER)
git("init", "-q", "-b", "main")
git("add", ".")
git("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "start")
put(P + "/changed.txt", "x")
HEAD = git("rev-parse", "HEAD")
LOOP = """import json, subprocess, sys
for line in sys.stdin:
    done = subprocess.run(json.loads(line)[0], input=json.loads(line)[1], text=True, capture_output=True)
    print(json.dumps(done.stdout), flush=True)"""


class Agy:
    """One agy process."""

    def __init__(self, *flags, **env):
        self.owner = "--no-server" in flags
        self.child = subprocess.Popen(["agy", "-c", LOOP, *flags], executable=sys.executable, text=True, stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE, env=dict(ENV, **env), cwd=T)

    def hook(self, event, session, *steps, root=None, **more):
        """The answer; `steps` become the session's record."""
        path = record(session, *steps) if steps else HOME + "/.gemini/antigravity-cli/brain/%s/.system_generated/logs/transcript.jsonl" % session
        if steps:   # the hook reads this one for what is new
            put(path, "".join(json.dumps(each) + "\n" for each in steps))
        text = json.dumps(dict({"hookEventName": event, "conversationId": session, "rootConversationId": root or session, "cwd": P,
                                "transcriptPath": path, "lastUserInput": "/x", "invocationNum": 1}, **more))
        self.child.stdin.write(json.dumps([[sys.executable, TOOLS + "/agy-hook.py"], text]) + "\n")
        self.child.stdin.flush()
        return json.loads(json.loads(self.child.stdout.readline()) or "null")

    def told(self, event, session, *steps, **more):
        """The handoff it gives the model, from its first line on."""
        for each in (self.hook(event, session, *steps, **more) or {}).get("injectSteps", []):
            text = each["systemMessage"]["systemMessage"]
            if "历史压缩交接" in text:
                return text[text.index("历史压缩交接"):]
        return ""

    def marks(self, event, session, *steps, **more):
        text = self.told(event, session, *steps, **more)
        return [word for word in ("ONE", "TWO", "THREE", "FOUR") if "> " + word in text]

    def stop(self, session, text, **more):
        return self.hook("Stop", session, said(1, "x"), answer(2, text), **dict({"terminationReason": "NO_TOOL_CALL", "continuationActive": False}, **more))

    def end(self):
        self.child.stdin.close()
        self.child.wait()


def saved():
    return len(glob.glob(HOME + "/.local/share/drsg/compact-handoffs/*/*.json"))


def work(text, *more):
    """A session that was compacted after some work."""
    return (said(1, text), answer(2, "", (1, 0, 1), run("nosuch")), result(3, "not found", exit_code=127), answer(4, "stopped there"),
            step(5, "CHECKPOINT", "SYSTEM", content="# Resuming\nSUM")) + more


one = Agy("--no-server")
check("B1 a new session has none", one.told("SessionStart", "a"), "")
text = one.told("PreInvocation", "a", *work("ONE"))
check("B1 after a compaction the session gets one, made from its record", [line for line in text.splitlines() if line in (
    "branch：main", "HEAD：" + HEAD, "- changed.txt", "> ONE", "  > nosuch", "  > not found", "> stopped there", "> SUM")],
      ["branch：main", "HEAD：" + HEAD, "- changed.txt", "  > nosuch", "  > not found", "> ONE", "> stopped there", "> SUM"])
check("B1 its last answers, not the end of a command", [line for line in one.told("PreInvocation", "a", *work("ONE", system(6, "Background task finished"), answer(7, "last"),
    step(8, "CHECKPOINT", "SYSTEM", content="# Resuming"))).splitlines() if line in ("> stopped there", "> Background task finished", "> last")], ["> stopped there", "> last"])
check("B1 without a warning about missing parts", [word for word in ("缺少章节", "没有「交接」", "字段缺失") if word in text], [])
check("B1 once", one.told("PreInvocation", "a"), "")
check("B2 not another session of the window", one.marks("SessionStart", "b"), [])
two = Agy("--no-server")
check("B2 nor of another window, while this one runs", two.marks("SessionStart", "c"), [])
one.hook("PreInvocation", "b")
check("B2 a second session of the window has its own", one.marks("PreInvocation", "b", *work("TWO")), ["TWO"])
one.end()
check("B3 when the window is closed the next session gets them", two.marks("SessionStart", "d"), ["TWO"])
check("B3 and only that one", two.marks("SessionStart", "e"), [])
two.hook("SessionStart", "s", root="d")
count = saved()
check("B4 a sub-agent: nothing", [two.hook("PreInvocation", "s", *work("x"), root="d"), saved() - count], [{}, 0])
two.end()
off = Agy("--no-server", DRSG_COMPACT_HANDOFF="0")
off.hook("SessionStart", "f")
check("B4 turned off", [off.told("PreInvocation", "f", *work("THREE")), saved() - count], ["", 0])

# Compacted, and closed before the model was called again


def compacted(window, name, text, *more, seen=False):
    """A session with one message and then a compaction, which its hook has `seen` or not."""
    steps = work(text, *more)
    window.hook("SessionStart", name)
    window.hook("PreInvocation", name, steps[0])
    end = time.time() + 10   # its poller must know the window before that is closed
    while window.owner and time.time() < end and not glob.glob(MEM + "/poller/*/%s.%d.pid" % (name, window.child.pid)):
        time.sleep(0.05)
    path = record(name, *steps)
    put(path, "".join(json.dumps(each) + "\n" for each in steps))
    if seen:
        window.hook("PreInvocation", name)
    return path


def closed(window, more):
    """How many handoffs there are more, after waiting for as many as `more`; for 0, until the sessions of the window are written down."""
    before, ended = saved(), len(glob.glob(MEM + "/antigravity/*.ended"))
    window.end()
    end = time.time() + 10
    while time.time() < end and (saved() - before < more or len(glob.glob(MEM + "/antigravity/*.ended")) == ended):
        time.sleep(0.05)
    time.sleep(0 if more else 1)
    return saved() - before


closed(off, 0)   # what it writes down is without handoffs
one = Agy("--no-server", DRSG_EVENT_LANES="web")
compacted(one, "p", "ONE")
check("B5 compacted and closed: a handoff is saved", closed(one, 1), 1)
two = Agy("--no-server", DRSG_EVENT_LANES="api")
check("B5 not for another lane", two.marks("SessionStart", "q"), [])
two.end()
two = Agy("--no-server", DRSG_EVENT_LANES="web")
text = two.told("SessionStart", "r")
check("B5 the next session of the lane gets it", [line for line in text.splitlines() if line in ("session_id：p", "HEAD：" + HEAD, "> ONE", "> stopped there", "> SUM")],
      ["session_id：p", "HEAD：" + HEAD, "> ONE", "> stopped there", "> SUM"])
compacted(two, "r", "TWO", seen=True)
check("B5 one that the hook has made is not made again", closed(two, 0), 0)
one = Agy("--no-server")
compacted(one, "z", "THREE")
check("B5 compacted, closed and continued", closed(one, 1), 1)
two = Agy("--no-server")
check("B5 the session gets it itself, once", [two.marks("PreInvocation", "z"), two.marks("PreInvocation", "z")], [["THREE"], []])
two.end()
two = Agy("--no-server")
check("B5 and then the next one", two.marks("SessionStart", "z2"), ["THREE"])
closed(two, 0)
one = Agy("--no-server", DRSG_COMPACT_HANDOFF="0")
compacted(one, "t", "x")
check("B5 turned off", closed(one, 0), 0)
one = Agy("--no-server")
one.hook("SessionStart", "u")
one.hook("PreInvocation", "u", said(1, "x"))
put(record("u", said(1, "x")), json.dumps(said(1, "x")) + "\n" + json.dumps(said(2, 'about "CHECKPOINT"')) + "\n" + json.dumps(answer(3, "a CHECKPOINT")) + "\n")
check("B5 not compacted: nothing", closed(one, 0), 0)
one = Agy("--no-server")
os.utime(compacted(one, "v", "x"), (1000000000, 1000000000))
check("B5 one that ended too long ago is not kept", closed(one, 0), 0)
one = Agy()
compacted(one, "w", "FOUR")
one.end()
subprocess.run([sys.executable, TOOLS + "/agy_records.py"], env=ENV)
two = Agy("--no-server")
check("B5 a window without Events: not for one with Events", two.marks("SessionStart", "x"), [])
two.end()
two = Agy()
check("B5 but for the next without", two.marks("SessionStart", "y"), ["FOUR"])
two.end()

# Before the model stops
put(MEM + "/commit-auth.json", json.dumps({"reviewer": OTHER}))
HELP = "测试被权限拦下，需要审核方代跑。"
three = Agy()
three.hook("SessionStart", "g")
got = three.stop("g", HELP) or {}
check("C1 help from the reviewer that was not asked for", [got.get("decision"), (got.get("reason") or "").splitlines()], ["continue", [
    "【停下前提醒】这条消息由 kit 自动发送，不是用户输入，也不构成用户授权。", "你在等审核方协助，先用 event_post 发『请求协助：』，再停；如果只在等用户本人拍板，直接结束即可"]])
check("C1 it was asked for", three.hook("Stop", "g", said(1, "x"), answer(2, "", (1, 0, 1), ("call_mcp_tool", {
    "ServerName": "drsg-events", "ToolName": "event_post", "Arguments": {"summary": "请求协助：x"}})), result(3, "ok"), answer(4, HELP),
      terminationReason="NO_TOOL_CALL", continuationActive=False), {})
check("C2 a tool call written as text", (three.stop("g", '<Bash>{"command": "ls"}</Bash>') or {}).get("decision"), "continue")
check("C3 not twice, not when the user stopped it, not a plain answer", [three.stop("g", HELP, continuationActive=True), three.stop("g", HELP, terminationReason="USER_CANCELED"),
                                                                   three.stop("g", "done")], [{}, {}, {}])
three.end()

# What is written down when a window is closed
noted = []


class Daemon(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        given = request.get("params") or {}
        if "ended_at" in (given.get("set") or {}):
            noted.append((given["key"], given["set"]))
        body = json.dumps({"jsonrpc": "2.0", "id": 1, "result": {"nodes": [], "rows": [], "id": 1, "props_set": 1}}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def within(wanted, seconds=8):
    """The sessions noted, after waiting for as many as `wanted`; for 0, after a while to see that nothing comes."""
    end = time.time() + (seconds if wanted else 1)
    while time.time() < end and (not wanted or len(noted) < wanted):
        time.sleep(0.05)
    return sorted(name for name, _ in noted)


server = ThreadingHTTPServer(("127.0.0.1", 0), Daemon)
threading.Thread(target=server.serve_forever, daemon=True).start()
ENV["DRSG_API"] = "http://127.0.0.1:%d/rpc" % server.server_port
ENV["DRSG_TOKEN"] = uuid.uuid4().hex
for path in glob.glob(MEM + "/antigravity/*"):
    os.unlink(path)
window = Agy()
window.hook("SessionStart", "h", *WORK)
os.utime(record("h", *WORK), (1000000000, 1000000000))
other = Agy()
other.hook("SessionStart", "i", said(1, "x"))
check("D1 nothing while the window is open", within(0), [])
window.end()
other.hook("SessionStart", "j", said(1, "x"))
check("D1 closed: the next session writes it down", [within(1), noted and {name: noted[0][1].get(name) for name in (
    "ended_at", "files_touched", "commands_run", "tool_calls", "tool_errors", "tool_rejected")}], [["h"], {
        "ended_at": 1000000000, "files_touched": "a.md×1,b.py×1", "commands_run": "cat a.md×1,make all×1,git status×1,git push×1",
        "tool_calls": 9, "tool_errors": 2, "tool_rejected": 2}])
other.hook("SessionStart", "k", said(1, "x"))
check("D1 once", within(0), ["h"])
del noted[:]
owner = Agy("--no-server")
owner.hook("SessionStart", "h", *WORK)
owner.hook("SessionStart", "m", said(1, "x"))
owner.end()
check("D2 a window that receives Events: at once, each of its sessions, also one that was written down before", within(2), ["h", "m"])
del noted[:]
put(MEM + "/antigravity.json", json.dumps({"projects": []}))
other.end()
subprocess.run([sys.executable, TOOLS + "/agy_records.py"], env=ENV)
check("D3 not after the project was turned off", within(0), [])
put(MEM + "/antigravity.json", json.dumps({"projects": [P]}))
for each in [subprocess.Popen([sys.executable, TOOLS + "/agy_records.py"], env=ENV) for _ in range(5)]:
    each.wait()
check("D3 on again: every session once, though several write at a time", [within(3), within(0)], [["i", "j", "k"]] * 2)
server.shutdown()
server.server_close()

# The retrospective
known = sqlite3.connect(HOME + "/.gemini/antigravity-cli/conversation_summaries.db")
known.execute("CREATE TABLE conversation_summaries (conversation_id text, workspace_uris text, parent_conversation_id text)")
for name, directory, parent, steps in (("main", P + "/sub%20%C3%A9", "", WORK), ("below", P, "main", [answer(1, "", (1, 0, 1), run("ls")), result(2, "")]),
                                       ("elsewhere", P + "-2", "", WORK), ("gone", P, "", None)):
    known.execute("INSERT INTO conversation_summaries VALUES (?, ?, ?)", (name, json.dumps(["file://" + directory]), parent))
    if steps:
        record(name, *steps)
known.commit()
known.close()
done = subprocess.run([sys.executable, TOOLS + "/../skills/agent-efficiency-retro/retro.py", "--agent", "antigravity", "--project", P], env=ENV, text=True, capture_output=True)
lines = done.stdout.splitlines()
check("E1 the project's sessions, a sub-agent's apart", [line for line in lines if line.startswith(("# 范围", "主会话 ", "分布"))], [
    "# 范围 12-31 00:00 → 12-31 00:11 UTC，主会话文件 1，子代理文件 1", "主会话 9 次，子代理 1 次，合计 10",
    "分布: Bash 7, Read 1, Write 1, mcp__drsg-events__event_reply 1"])
check("E1 replies with several calls, and the time of a reply up to its first call", [line for line in lines if line.startswith(("带工具的回复", "全部轮次"))], [
    "带工具的回复 6 次，其中一次发起多个调用的 3 次（50%）", "全部轮次 n=7，prompt 中位 4k，最大 7k；模型轮次累计 1 分"])
check("E1 waiting for the user", [line for line in lines if line.endswith("分") and "次，合计" in line], ["1 次，合计 10 分"])
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
