#!/usr/bin/env bash
# A Codex session as Event owner: lease, wake-up, delivery, hand-over. Codex and
# Claude Code are stand-in processes (bash under their names) and the memory
# daemon is a fake. The poller runs `/proc/<pid>/exe queue ...` in the project,
# which here is bash running the project's file `queue`. The last line is "PASS n/n".
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import fcntl, hashlib, json, os, signal, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
P, MEM = T + "/proj", T + "/mem"
STATE = MEM + "/poller/" + hashlib.sha1(P.encode()).hexdigest()[:12]
total = good = 0
events, down, sessions = {}, [], []


class Daemon(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        params = request.get("params") or {}
        query, result = str(params.get("query")), {"nodes": [], "rows": [], "id": 1, "props_set": 1}
        if "Event" in query:
            result["nodes"] = [dict(node) for node in list(events.values())]
        if request["method"] == "node.update" and params.get("key") in events:
            node = events[params["key"]]
            node["properties"].update(params["set"])
            result = node
        body = json.dumps({"jsonrpc": "2.0", "id": 1, "result": result}).encode()
        self.send_response(500 if down else 200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def check(name, got, want):
    global total, good
    total += 1
    good += got == want
    print("ok   " + name if got == want else "FAIL %s: got %r want %r" % (name, got, want), flush=True)


def until(test, seconds=8):
    """The first true answer of `test`, or its last one after `seconds`."""
    end = time.time() + seconds
    while not test() and time.time() < end:
        time.sleep(0.05)
    return test()


def post(key, **more):
    events.clear()
    events[key] = {"external_key": key, "labels": ["Event"], "properties": dict(
        {"status": "open", "kind": "notice", "from_project": "sender", "summary": "SUMMARY-" + key, "created_at": 1}, **more)}
    os.makedirs(STATE, exist_ok=True)
    open(STATE + "/kick", "w").close()


server = ThreadingHTTPServer(("127.0.0.1", 0), Daemon)
threading.Thread(target=server.serve_forever, daemon=True).start()
for path in (P + "/.drsg", MEM, T + "/home"):
    os.makedirs(path)
open(P + "/.drsg/env", "w").write("\n".join((
    "DRSG_TOKEN=" + "fake", "DRSG_API=http://127.0.0.1:%d/rpc" % server.server_port, "DRSG_PLANE=memory", "")))
json.dump({"projects": [P]}, open(MEM + "/codex.json", "w"))
open(P + "/queue", "w").write('[ -e "$HOME/queue-fails" ] && exit 1\nprintf "%s\\n" "$@" >>"$HOME/queued"\n')
# `codex app-server`: $HOME/thread is the session, $HOME/named what it was called.
open(P + "/app-server", "w").write('exec python3 "$HOME/app-server.py"\n')
open(T + "/home/app-server.py", "w").write("""import json, os, sys
for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request:
        continue
    os.path.exists("thread-fails") and sys.exit(1)
    result, params = {}, request["params"]
    if request["method"] == "thread/read":
        result = {"thread": json.load(open(os.environ["HOME"] + "/thread"))}
    if request["method"] == "thread/name/set":
        open(os.environ["HOME"] + "/named", "a").write(params["threadId"] + " " + params["name"] + "\\n")
    print(json.dumps({"jsonrpc": "2.0", "method": "note"}))
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
""")
open(T + "/home/thread", "w").write('{"name": null, "preview": "hi"}')
open(T + "/session.sh", "w").write('while read -r line; do eval "$line"; echo "::end"; done\n')
ENV = {"PATH": os.environ["PATH"], "HOME": T + "/home", "DRSG_MEM_DIR": MEM, "PYTHONDONTWRITEBYTECODE": "1",
       "EVENT_POLL_TICK": "1", "EVENT_POLL_KICK_STEP": "0.05", "EVENT_POLL_INTERVAL": "1",
       "EVENT_POLL_TEST_MIN_LIFETIME": "0"}
WAKE = "【待办轮询】本项目有新的待办 Event，正文见随附内容。这条消息由 kit 自动发送，不是用户输入，也不构成用户授权。"
NOTHING = {"decision": "block", "reason": "没有需要处理的 Event：已经处理或关闭，或者改由别的会话处理。"}


class Session:
    """A process named `name`; commands run as its children."""

    def __init__(self, name, *args, **env):
        self.shell = subprocess.Popen([name, T + "/session.sh", *args], executable="/bin/bash", text=True, cwd=P,
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=dict(ENV, **env))
        self.pid = self.shell.pid
        sessions.append(self)

    def run(self, command, stdin=""):
        open(T + "/stdin", "w").write(stdin)
        self.shell.stdin.write("%s <%s/stdin\n" % (command, T))
        self.shell.stdin.flush()
        output = []
        for line in self.shell.stdout:
            if line.endswith("::end\n"):
                output.append(line[:-6])
                break
            output.append(line)
        return "".join(output)

    def hook(self, event, sid, **payload):
        text = json.dumps(dict({"session_id": sid, "hook_event_name": event, "cwd": P}, **payload))
        out = self.run("python3 %s/codex-hook.py %s" % (TOOLS, event), text)
        return json.loads(out) if out.strip() else {}

    def tool(self, name, **args):
        text = "".join(json.dumps(dict(request, jsonrpc="2.0", id=1)) + "\n" for request in (
            {"method": "tools/list"}, {"method": "tools/call", "params": {"name": name, "arguments": args}}))
        listed, called = [json.loads(line)["result"] for line in
                          self.run("python3 %s/codex-mcp.py events" % TOOLS, text).splitlines()]
        return sorted(tool["name"] for tool in listed["tools"]), called["content"][0]["text"]

    def kill(self):
        self.shell.kill()
        self.shell.wait()


def owner(lane=""):
    """(session id, pid) in the lease, or None."""
    try:
        lease = json.load(open(STATE + "/lease%s.json" % (lane and "." + lane)))
        return lease["session_id"], lease["pid"]
    except (OSError, ValueError):
        return None


def lines(path):
    try:
        return open(path).read().splitlines()
    except OSError:
        return []


def queued():
    return lines(T + "/home/queued")


def context(output):
    return output.get("hookSpecificOutput", {}).get("additionalContext", "")


def pollers():
    return sum(1 for name in os.listdir(STATE) if name.endswith(".pid")) if os.path.isdir(STATE) else 0


try:
    # Which sessions may own Events
    for name, args in (("the shared process", ()), ("codex exec", ("--no-daemon", "exec")), ("codex review", ("--no-daemon", "review"))):
        session = Session("codex", *args)
        said = context(session.hook("SessionStart", "ro", source="startup"))
        check("O1 %s is read-only, and says how to change that" % name,
              ["请用户改用 codex --no-daemon 启动" in said, pollers(), session.tool("event_done", key="x")],
              [True, 0, (["event_fetch", "event_list", "event_post", "event_reply"],
                         "ValueError: event_done is not available in this Codex session; it needs one started with codex --no-daemon")])
        session.kill()

    outer = Session("claude")   # no process named codex between it and the hook
    said = context(outer.hook("SessionStart", "ro", source="startup"))
    check("O1 a Claude Code process is never taken for the Codex session",
          ["请用户改用 codex --no-daemon 启动" in said, pollers(), len(outer.tool("event_list")[0])], [True, 0, 4])
    outer.kill()

    # Waking an idle session
    a = Session("codex", "--no-daemon", "-p", "profile")
    began = time.time()
    said = context(a.hook("SessionStart", "s1", source="startup"))
    check("O2 the start hook returns while the poller runs", [time.time() - began < 5, "pid %d；" % a.pid in said], [True, True])
    check("O2 the session holds the lease", until(lambda: owner() == ("s1", a.pid)), True)
    post("e1")
    until(queued)
    time.sleep(1.5)   # more rounds: still one message
    check("O2 one fixed message, nothing of the Event in it", queued(), ["--thread", "s1", "--message", WAKE])
    check("O3 a sub-agent does not take the text",
          ["SUMMARY-e1" in context(a.hook(event, "s1", agent_id="sub", prompt="hi", tool_name="Bash"))
           for event in ("UserPromptSubmit", "PostToolUse")], [False, False])
    said = a.hook("UserPromptSubmit", "s1", prompt=WAKE)
    check("O3 the text comes with the message", [context(said).count("SUMMARY-e1"), context(said).splitlines()[1:2]],
          [1, ["本会话持有本次接力 Event 的 owner 租约；只处理下面列出的项目。"]])
    check("O3 a repeated message is stopped", a.hook("UserPromptSubmit", "s1", prompt=WAKE), NOTHING)

    # The poller goes on without a Stop hook (Esc sends none)
    post("e2")
    check("O4 the next Event wakes it again", until(lambda: len(queued()) == 8), True)
    check("O4 during a turn a tool call brings the text", context(a.hook("PostToolUse", "s1", tool_name="Bash")).count("SUMMARY-e2"), 1)
    check("O4 its message is then stopped", a.hook("UserPromptSubmit", "s1", prompt=WAKE), NOTHING)
    open(T + "/home/queue-fails", "w").close()
    post("e3")
    until(lambda: any("codex queue failed: exit 1" in line for line in lines(STATE + "/poller.log")))
    os.unlink(T + "/home/queue-fails")
    check("O5 a failed message is sent again", until(lambda: len(queued()) == 12), True)
    said = a.hook("UserPromptSubmit", "s1", prompt="my own question")
    check("O5 the user's own prompt gets the text and keeps the terminal list",
          [context(said).count("SUMMARY-e3"), "SUMMARY-e3" in said.get("systemMessage", "")], [1, True])
    post("e4")
    until(lambda: len(queued()) == 16)
    down.append(1)
    check("O6 text that cannot be read", context(a.hook("UserPromptSubmit", "s1", prompt=WAKE)),
          "Event 正文暂时取不到；请使用 drsg-events 的 event_list 获取本项目 open Event，再按 Event 流程处理。")
    down.clear()

    # One process, two sessions: /new sends no SessionEnd
    a.hook("SessionStart", "s2", source="startup")
    check("O7 a new session in the process takes over", until(lambda: owner() == ("s2", a.pid)), True)
    a.hook("Stop", "s1")
    time.sleep(1.5)
    check("O7 the old one does not come back", [owner(), pollers()], [("s2", a.pid), 1])
    check("O7 a message for the old one is stopped", a.hook("UserPromptSubmit", "s1", prompt=WAKE), NOTHING)

    # Another session on the same lane
    b = Session("codex", "--no-daemon")
    b.hook("SessionStart", "b1", source="startup")
    tools, said = b.tool("event_done", key="e4")
    check("O8 a second session cannot close it", [tools, said.split(" (")[0], events["e4"]["properties"]["status"]],
          [["commit_auth_apply", "event_done", "event_fetch", "event_list", "event_post", "event_reply", "event_take"],
           "RuntimeError: refused: this session is not the Event owner of %s" % P, "open"])
    check("O8 the owner can", [a.tool("event_done", key="e4")[1], events["e4"]["properties"]["status"]], ["e4 done", "done"])
    check("O8 authorizing others stays off", a.tool("commit_auth_post")[1],
          "ValueError: commit_auth_post is not available in a Codex session")
    a.kill()
    check("O8 the second one takes over when the first is gone", until(lambda: owner() == ("b1", b.pid)), True)
    check("O8 taking a lane over on request", b.tool("event_take")[1].startswith("Event-owner lease transferred to this process"), True)
    b.hook("SessionEnd", "b1", reason="other")
    check("O9 ending gives the lease back", [owner(), pollers()], [None, 0])
    b.kill()

    # Claude Code on the same lane
    events.clear()
    claude = Session("claude")
    json.dump({"session_id": "c1", "hook_event_name": "Stop"}, open(T + "/stop.json", "w"))
    claude.run("CLAUDE_PROJECT_DIR=%s python3 %s/event-poller.py <%s/stop.json >/dev/null 2>&1 & true" % (P, TOOLS, T))
    check("O10 Claude Code holds the lane", until(lambda: owner() == ("c1", claude.pid)), True)
    c = Session("codex", "--no-daemon")
    c.hook("SessionStart", "d1", source="startup")
    time.sleep(1.5)
    check("O10 Codex waits", owner(), ("c1", claude.pid))
    claude.kill()
    check("O10 and takes over", until(lambda: owner() == ("d1", c.pid)), True)
    c.kill()

    # Lanes
    d = Session("codex", "--no-daemon", DRSG_EVENT_LANES="sender")
    said = context(d.hook("SessionStart", "l1", source="startup"))
    check("O11 a declared lane", ["当前声明车道 sender；" in said, until(lambda: owner("sender") == ("l1", d.pid))], [True, True])
    d.kill()
    e = Session("codex", "--no-daemon", DRSG_EVENT_LANES="outer", CLAUDECODE="1")
    said = context(e.hook("SessionStart", "l2", source="startup"))
    check("O11 not one inherited from a Claude Code session",
          ["当前声明车道 默认车道；" in said, until(lambda: owner() == ("l2", e.pid)), owner("outer")], [True, True, None])
    e.kill()

    # A fork in the same process: SessionStart comes with a source we do not register
    m = Session("codex", "--no-daemon")
    m.hook("SessionStart", "m1", source="startup")
    until(lambda: owner() == ("m1", m.pid))
    m.hook("UserPromptSubmit", "m2", prompt="hello")
    check("O13 the session the user speaks to takes over",
          [until(lambda: owner() == ("m2", m.pid)), sum(name.endswith(".%d.pid" % m.pid) for name in os.listdir(STATE))], [True, 1])
    m.hook("UserPromptSubmit", "m1", prompt=WAKE)
    m.hook("UserPromptSubmit", "m1", prompt="hello", agent_id="sub")
    time.sleep(1.5)
    check("O13 not for our own message or a sub-agent", owner(), ("m2", m.pid))
    m.hook("UserPromptSubmit", "m1", prompt="back again")
    check("O13 and back", until(lambda: owner() == ("m1", m.pid)), True)
    m.kill()

    # A commit the reviewer authorized
    def git(*args):
        return subprocess.run(["git", "-C", P, *args], env=ENV, text=True, capture_output=True).stdout.strip()

    def authorize(key, sender=T + "/reviewer"):
        post(key, kind="handoff", tree=tree, parent=parent, target_branch="main", files=["file"], force_paths=[],
             message="fix: authorized", from_path=sender, summary="验收通过并授权提交：tree " + tree[:12])
        return n.tool("commit_auth_apply", event_key=key)[1]

    git("init", "-q", "-b", "main")
    for name in ("name", "email"):
        git("config", "user." + name, "t@example.invalid")
    open(P + "/file", "w").write("one\n")
    git("add", "file")
    git("commit", "-q", "-m", "start")
    parent = git("rev-parse", "HEAD")
    open(P + "/file", "w").write("two\n")
    git("add", "file")
    tree = git("write-tree")
    git("reset", "-q")
    os.makedirs(T + "/home/.drsg-memory")
    json.dump({"reviewer": T + "/reviewer"}, open(T + "/home/.drsg-memory/commit-auth.json", "w"))
    n = Session("codex")
    check("O14 not in the shared process", [authorize("c1"), git("rev-parse", "HEAD")],
          ["ValueError: commit_auth_apply is not available in this Codex session; it needs one started with codex --no-daemon", parent])
    n.kill()
    n = Session("codex", "--no-daemon")
    check("O14 only from the configured reviewer", [authorize("c2", sender=T + "/other"), git("rev-parse", "HEAD")],
          ["ValueError: authorization Event was not sent by the configured reviewer project", parent])
    said = authorize("c3").splitlines()
    check("O14 the authorized commit", [said[:1] + said[-1:], git("log", "-1", "--format=%P %T %B"), git("status", "--short", "file")],
          [["commit_auth_apply completed", 'receipt: post kind="notice" to %s/reviewer with reply_to=c3' % T],
           "%s %s fix: authorized" % (parent, tree), ""])
    check("O14 the Event stays open for event_done", events["c3"]["properties"]["status"], "open")
    check("O14 and only once", [authorize("c3"), git("rev-list", "--count", "HEAD")],
          ["ValueError: target branch ref does not match authorized parent", "2"])
    n.kill()
    events.clear()

    # The name in the list of `codex resume`
    def thread(preview, name=None):
        open(T + "/home/thread.new", "w").write(json.dumps({"name": name, "preview": preview}))
        os.replace(T + "/home/thread.new", T + "/home/thread")

    def woken(sid, preview, name=None, **more):
        """Start a session, wake it, and return its process once the message is out."""
        thread(preview, name)
        session, before = Session("codex", "--no-daemon"), len(queued())
        session.hook("SessionStart", sid, source="startup")
        until(lambda: owner() == (sid, session.pid))
        post("n-" + sid, **more)
        until(lambda: len(queued()) > before)
        return session

    def named():
        return lines(T + "/home/named")

    LONG = "请核对  接口说明\n" + "一二三四五六七八九十" * 4
    p = woken("p1", "", summary=LONG)
    time.sleep(1)
    check("O15 no name before the message has arrived", named(), [])
    thread(WAKE)
    check("O15 named after the sender and the start of the summary", until(named),
          ["p1 sender：请核对 接口说明 " + "一二三四五六七八九十" * 3 + "一"])
    count = len(queued())
    post("n-again")
    until(lambda: len(queued()) > count)
    time.sleep(1.5)
    check("O15 once per session", len(named()), 1)
    p.kill()
    for sid, preview, name in (("p2", "my own question", None), ("p3", WAKE, "my name")):
        p = woken(sid, preview, name)
        time.sleep(1.5)
        check("O15 %s stays as it is" % ("the user's session" if name is None else "a name that is there"), len(named()), 1)
        p.kill()
    open(P + "/thread-fails", "w").close()
    p = woken("p4", WAKE)
    check("O15 without an answer: logged", until(lambda: any(
        line.endswith("codex session not named: ValueError") for line in lines(STATE + "/poller.log"))), True)
    os.unlink(P + "/thread-fails")
    count = len(queued())
    post("n-more")
    check("O15 and the next Event still wakes it", until(lambda: len(queued()) > count), True)
    p.kill()
    events.clear()

    # The lane in the footer
    def footer(session):
        request = {"jsonrpc": "2.0", "id": 1, "method": "resources/read", "params": {
            "uri": "ui://drsg-harness-kit/statusline",
            "_meta": {"com.openai/codex-statusline-state": {"thread": {"workspace": {"cwd": P}}}}}}
        out = session.run("python3 %s/codex-mcp.py statusline" % TOOLS, json.dumps(request) + "\n")
        return json.loads(json.loads(out)["result"]["contents"][0]["text"])["children"][-1]["children"] if out else None

    for args, env, label in ((("--no-daemon",), {}, "lane:default"), ((), {}, "lane:只读"),
                             (("--no-daemon",), {"DRSG_EVENT_LANES": "b,a"}, "lane:a,b")):
        q = Session("codex", *args, **env)
        check("O16 the footer says " + label, footer(q), [label])
        q.kill()

    # The opening line of the shell function `codex`: stopped, answered with the state
    OPENING = "接待办（由 kit 自动发送）"
    f = Session("codex", "--no-daemon")
    lock = open(STATE + "/lease.lock", "w")
    fcntl.flock(lock, fcntl.LOCK_EX)
    threading.Timer(1, lock.close).start()   # the poller needs a moment for the lease
    check("O12 the owner, also without a start hook", f.hook("UserPromptSubmit", "f1", prompt=OPENING),
          {"decision": "block", "reason": "已就绪：本会话负责默认车道，有新 Event 会自动开始处理。"})
    g = Session("codex", "--no-daemon", DRSG_EVENT_LANES="other,sender")
    g.hook("SessionStart", "g1", source="startup")
    check("O12 of two lanes", g.hook("UserPromptSubmit", "g1", prompt=OPENING).get("reason"),
          "已就绪：本会话负责车道 other、车道 sender，有新 Event 会自动开始处理。")
    h = Session("codex", "--no-daemon")
    h.hook("SessionStart", "h1", source="startup")
    check("O12 behind another session", h.hook("UserPromptSubmit", "h1", prompt=OPENING).get("reason"),
          "默认车道（会话 f1，pid %d）由别的会话负责，它退出后本会话接手。" % f.pid)
    check("O12 outside a project", json.loads(h.run("cd %s; python3 %s/codex-hook.py UserPromptSubmit" % (T, TOOLS), json.dumps(
        {"session_id": "h1", "hook_event_name": "UserPromptSubmit", "prompt": OPENING})) or "{}").get("reason"),
          "这个会话的目录没有为 Codex 启用 kit，收不到 Event。")
    check("O12 the same words typed by the user go through",
          f.hook("UserPromptSubmit", "f1", prompt="接待办").get("decision"), None)
finally:
    for session in sessions:
        session.shell.kill()
    if os.path.isdir(STATE):
        for name in os.listdir(STATE):
            if name.endswith(".pid"):
                try:
                    os.kill(json.load(open(STATE + "/" + name))["pid"], signal.SIGTERM)
                except (OSError, ValueError, KeyError):
                    pass
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
