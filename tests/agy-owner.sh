#!/usr/bin/env bash
# Antigravity (agy) sessions as Event owners: who polls, the waiting command, the wake-up, the
# Event tools. A process named agy runs the real hook, poller and MCP server; the memory
# daemon is a fake. The last line is "PASS n/n".
set -u
unset CLAUDE_CONFIG_DIR CLAUDE_PROJECT_DIR CODEX_HOME DSH_HOME DRSG_MEM_DIR DRSG_HOST DRSG_HARNESS DRSG_EVENT_LANES CLAUDECODE EVENT_POLL_OWNER_PID
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import glob, hashlib, json, os, re, signal, subprocess, sys, threading, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
P, MEM, HOME = T + "/it's a project", T + "/mem", T + "/home"
STATE = MEM + "/poller/" + hashlib.sha1(P.encode()).hexdigest()[:12]
events, total, good, windows = {}, 0, 0, []


class Daemon(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        given = request.get("params") or {}
        nodes = [node for key, node in list(events.items()) if (given.get("params") or {}).get("key") in (None, key)] if "Event" in str(given.get("query")) else []
        if given.get("query") == "MATCH (p:Project) RETURN p":
            nodes = [{"id": 7, "properties": {"path": P}}]
        result = {"nodes": nodes, "rows": [], "id": 1, "props_set": 1}
        if request["method"] == "node.update" and "status" in given["set"]:
            result = events[given["key"]]
            result["properties"].update(given["set"])
        body = json.dumps({"jsonrpc": "2.0", "id": 1, "result": result}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def check(name, got, want):
    global total, good
    total += 1
    good += got == want
    print("ok   " + name if got == want else "FAIL %s: got %r want %r" % (name, got, want), flush=True)


def git(*args, **env):
    return subprocess.run(["git", "-C", P, *args], text=True, capture_output=True, env=dict(ENV, **env)).stdout.strip()


def until(test, seconds=8):
    """The first true answer of `test`, or its last one after `seconds`."""
    end = time.time() + (seconds if total - good < 4 else 1)   # plainly broken: do not wait for each
    while not test() and time.time() < end:
        time.sleep(0.05)
    return test()


def post(key, **more):
    events[key] = {"external_key": key, "labels": ["Event"], "properties": dict(
        {"status": "open", "kind": "notice", "from_project": "sender", "summary": "SUMMARY-" + key, "created_at": 1}, **more)}
    open(STATE + "/kick", "w").close()


server = ThreadingHTTPServer(("127.0.0.1", 0), Daemon)
threading.Thread(target=server.serve_forever, daemon=True).start()
for path in (P + "/.drsg", MEM, HOME, STATE):
    os.makedirs(path)
for path in (P + "/.drsg/env", MEM + "/env"):
    open(path, "w").write("DRSG_TOKEN=%s\nDRSG_API=http://127.0.0.1:%d/rpc\nDRSG_PLANE=memory\n" % (uuid.uuid4().hex, server.server_port))
open(MEM + "/antigravity.json", "w").write(json.dumps({"projects": [P]}))
ENV = {"PATH": os.environ["PATH"], "HOME": HOME, "DRSG_MEM_DIR": MEM, "PYTHONDONTWRITEBYTECODE": "1", "EVENT_POLL_TICK": "1",
       "EVENT_POLL_KICK_STEP": "0.05", "EVENT_POLL_INTERVAL": "1", "EVENT_POLL_TEST_MIN_LIFETIME": "0", "EVENT_POLL_LEASE_STALE": "60",
       "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
# Runs what it is told to, as agy does: a hook, a background command, or a line for its one MCP server.
AGY = """import json, subprocess, sys
PYTHON = %r   # sys.executable would be looked up by the name agy
mcp, running = None, []
for line in sys.stdin:
    kind, text = json.loads(line)
    if kind == "hook":
        out = subprocess.run([PYTHON, %r], input=text, text=True, capture_output=True).stdout
    elif kind == "run":
        running.append(subprocess.Popen(["bash", "-c", text]))
        out = "null"
    elif kind == "running":
        out = json.dumps([child.poll() is None for child in running])
    else:
        mcp = mcp or subprocess.Popen([PYTHON, %r, "events"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        mcp.stdin.write(text + "\\n")
        mcp.stdin.flush()
        out = mcp.stdout.readline()
    print(json.dumps(out), flush=True)""" % (sys.executable, TOOLS + "/agy-hook.py", TOOLS + "/agy-mcp.py")


class Window:
    """One agy process; `flags` are its arguments, `env` is added to its environment."""

    def __init__(self, *flags, **env):
        self.child = subprocess.Popen(["agy", "-c", AGY] + list(flags or ("--no-server",)), executable=sys.executable, text=True,
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=dict(ENV, **env), cwd=P)
        self.pid = self.child.pid
        windows.append(self)

    def ask(self, kind, text=""):
        self.child.stdin.write(json.dumps([kind, text]) + "\n")
        self.child.stdin.flush()
        return json.loads(json.loads(self.child.stdout.readline()) or "null")

    def hook(self, event, session="a", root=None, **more):
        return self.ask("hook", json.dumps(dict({"hookEventName": event, "conversationId": session, "rootConversationId": root or session, "cwd": P,
                                                 "transcriptPath": T + "/%s.jsonl" % session, "lastUserInput": "hello"}, **more)))

    def call(self, session="a", number=0, **more):
        """What a call of the model brings, by its kinds; `number` counts the calls of a turn."""
        return told([step["systemMessage"]["systemMessage"] for step in self.hook("PreInvocation", session, invocationNum=number, **more).get("injectSteps", [])])

    def says(self, session="a"):
        """The user sends a message."""
        with open(T + "/%s.jsonl" % session, "a") as stream:
            stream.write('{"type": "USER_INPUT"}\n')
        return self.call(session)

    def stop(self, session="a", **more):
        got = self.hook("Stop", session, **dict({"terminationReason": "NO_TOOL_CALL", "continuationActive": False}, **more))
        return [got["decision"], told([got["reason"]])] if got else None

    def tool(self, command, session="a", root=None):
        return self.hook("PreToolUse", session, root, toolCall={"id": "1", "name": "run_command", "args": {"CommandLine": command, "WaitMsBeforeAsync": 500}})

    def wait(self, session="a"):
        """The model runs the waiting command."""
        got = self.tool("drsg-events-wait", session)
        self.ask("run", got["overwrite"]["CommandLine"])
        return got

    def waits(self):
        return self.ask("running")

    def event(self, name, session="a", root=None, **given):
        meta = {"antigravity.google/conversation_id": session, "antigravity.google/root_conversation_id": root or session}
        got = self.ask("mcp", json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": given, "_meta": meta}}))
        return got["result"]["content"][0]["text"]

    def end(self):
        self.child.stdin.close()
        self.child.wait()


ARM, REMIND = "【kit】现在先用 run_command 运行 `drsg-events-wait`：", "【停下前提醒】这条消息由 kit 自动发送，不是用户输入，也不构成用户授权。\n"


def told(texts):
    """Short names for the texts: brief, wait, reminder, nothing, and the Events by their key."""
    found = []
    for text in texts:
        found += (["reminder"] if text.startswith(REMIND) else []) + re.findall(r"SUMMARY-([\w-]+)", text if "【正文接力】" in text else "")
        found += (["brief"] if "# dr-strange memory" in text else []) + (["nothing"] if "没有需要处理的 Event" in text else []) + (["wait"] if ARM in text else [])
    return found


def owner(lane=""):
    """(session, pid) of the live holder of a lane, or None."""
    try:
        lease = json.load(open(STATE + "/lease%s.json" % ("." + lane if lane else "")))
        return (lease["session_id"], lease["pid"]) if os.path.exists("/proc/%d" % lease["pid"]) else None
    except (OSError, ValueError):
        return None


def pollers():
    """The sessions with a live poller."""
    found = []
    for path in glob.glob(STATE + "/*.pid"):
        try:
            if os.path.exists("/proc/%d" % json.load(open(path))["pid"]):
                found.append(os.path.basename(path).split(".")[0])
        except (OSError, ValueError):
            pass
    return sorted(found)


def bells():
    return sorted(os.path.basename(path).rpartition(".")[0] for path in glob.glob(glob.escape(P) + "/.drsg/agy-wait.*"))


try:
    # W1: a session begins, waits, is woken
    one = Window()
    begun = one.hook("SessionStart")["injectSteps"][0]["systemMessage"]["systemMessage"]
    check("W1 it polls for the default lane, and is told what it is", [until(owner), pollers(), "当前声明车道 默认车道" in begun], [("a", one.pid), ["a"], True])
    check("W1 with the first message it is told to wait for Events", one.says(), ["wait"])
    got = one.wait()
    BELL = P + "/.drsg/agy-wait.a.%d" % one.pid
    check("W1 the word becomes the command, without a question", got, {"decision": "auto_approve", "overwrite": {
        "CommandLine": ": waits for Events; while [ -e '%s' ] && kill -0 $PPID 2>/dev/null; do sleep 1; done" % BELL.replace("'", "'\\''"),
        "WaitMsBeforeAsync": 500, "toolSummary": "Waits for Events"}})
    check("W1 later calls, the end of the turn and the next message bring nothing", [one.call(number=1), one.stop(), one.says()], [[], None, []])
    check("W1 it waits", one.waits(), [True])
    post("evt-1")
    check("W1 an Event ends the wait", until(lambda: not one.waits()[0]), True)
    check("W1 and the turn that follows gets its text, once", [one.call(), one.call(number=1)], [["evt-1", "wait"], []])
    check("W1 it goes on polling", pollers(), ["a"])
    one.wait()
    check("W1 it is not told again, nor when a turn begins for another reason", [one.stop(), one.waits(), one.call()], [None, [False, True], []])
    # W2: an Event while the session works, or when nobody waits
    post("evt-2")
    until(lambda: not one.waits()[-1])
    check("W2 it works: the next call of the model has the text", one.call(number=3), ["evt-2", "wait"])
    check("W2 the model did not wait again: one reminder in a turn", [one.stop(), one.stop(continuationActive=True)], [["continue", ["reminder", "wait"]], None])
    check("W2 none when the user stopped it", one.stop(terminationReason="CANCELLED"), None)
    post("evt-3")
    until(lambda: "evt-3" in open(STATE + "/a.%d.seen.json" % one.pid).read())
    check("W2 an Event at the end of a turn is told before it stops", one.stop(), ["continue", ["reminder", "evt-3", "wait"]])
    one.wait()
    post("evt-4")
    until(lambda: not one.waits()[-1])
    events["evt-4"]["properties"]["status"] = "done"
    check("W2 closed before the turn began: the model is told so", one.call(), ["nothing", "wait"])
    post("evt-5")
    until(lambda: "evt-5" in open(STATE + "/a.%d.seen.json" % one.pid).read())
    one.wait()
    check("W2 what came before the command began ends it at once", until(lambda: not one.waits()[-1], 3), True)
    check("W2 a message of the user brings it too", one.says(), ["evt-5", "wait"])
    # W3: who may close
    check("W3 the owner closes an Event", [one.event("event_done", key="evt-1"), events["evt-1"]["properties"]["status"]], ["evt-1 done", "done"])
    check("W3 another session of the window may not, a sub-agent neither", [one.event("event_done", "b", key="evt-2").split(" (")[0], one.event("event_done", "c", "a", key="evt-2")],
          ["RuntimeError: refused: this session is not the Event owner of " + P,
           "FieldRejected: event_done is not available in a sub-agent; leave it to the agent that started you"])
    check("W3 they stay open", events["evt-2"]["properties"]["status"], "open")
    # W4: sessions of one window
    one.wait()
    one.hook("SessionStart", "b")
    check("W4 a new session of the window polls in place of the old", [until(lambda: owner() == ("b", one.pid)), until(lambda: pollers() == ["b"])], [True, True])
    check("W4 the old one is not disturbed", one.waits()[-1], True)
    check("W4 the Events are the new one's", [until(lambda: os.path.exists(STATE + "/b.%d.seen.json" % one.pid) and "evt-5" in open(STATE + "/b.%d.seen.json" % one.pid).read()), one.call("b")],
          [True, ["evt-2", "evt-3", "evt-5", "wait"]])
    one.says()
    check("W4 the user returns to the old one", [until(lambda: owner() == ("a", one.pid)), until(lambda: pollers() == ["a"])], [True, True])
    check("W4 the user has the other one take over", ["transferred" in one.event("event_take", "b"), owner()], [True, ("b", one.pid)])
    # W5: windows
    two = Window()
    two.hook("SessionStart", "z")
    until(lambda: "z" in pollers())
    check("W5 a second window waits for the lane, and may not close", [owner(), "not the Event owner" in two.event("event_done", "z", key="evt-2")], [("b", one.pid), True])
    two.says("z")
    two.wait("z")
    one.end()
    check("W5 the first one ends: the second one has the lane and is woken", [until(lambda: owner() == ("z", two.pid)), until(lambda: not two.waits()[0])], [True, True])
    check("W5 nothing of the first is left", [until(lambda: pollers() == ["z"]), until(lambda: "agy-wait.a" not in bells() and "agy-wait.b" not in bells())], [True, True])
    two.call("z")
    two.wait("z")
    two.end()
    check("W5 nor of the second, once it ended", [until(lambda: pollers() == []), until(lambda: bells() == [])], [True, True])
    # W6: who does not take part
    for name, flags in (("a shared server", ("--x",)), ("one prompt", ("--no-server", "-p", "x")), ("one prompt, written otherwise", ("--no-server", "--print=x")), ("the web page", ("--no-server", "--hub"))):
        window = Window(*flags)
        text = window.hook("SessionStart", "n")["injectSteps"][0]["systemMessage"]["systemMessage"]
        check("W6 %s: read-only, no poller, no command" % name,
              ["要接 Event，请用户改用 agy --no-server 启动（恢复会话用 agy --no-server -c）。" in text, window.says("n"), window.stop("n"), window.tool("drsg-events-wait", "n"), pollers(),
               window.event("event_done", "n", key="evt-2")],
              [True, [], None, {"decision": "deny", "reason": "本会话不接 Event，不用运行它。"}, [],
               "ValueError: event_done is not available in this Antigravity session; it needs one started with agy --no-server"])
        window.end()
    three = Window()
    check("W6 nor a sub-agent", [three.hook(event, "c", "a", terminationReason="NO_TOOL_CALL") for event in ("SessionStart", "PreInvocation", "Stop")]
          + [three.tool("drsg-events-wait", "c", "a")["decision"], pollers()], [{}, {}, {}, "deny", []])
    three.end()
    # W7: lanes
    for name, env, lane in (("declared", {"DRSG_EVENT_LANES": "sender"}, "sender"), ("of a Claude Code session around it: not used", {"DRSG_EVENT_LANES": "sender", "CLAUDECODE": "1"}, "")):
        window = Window(**env)
        text = window.hook("SessionStart", "l")["injectSteps"][0]["systemMessage"]["systemMessage"]
        check("W7 a lane " + name, [until(lambda: owner(lane)), "当前声明车道 %s；" % (lane or "默认车道") in text], [("l", window.pid), True])
        if lane:
            check("W7 its owner closes what belongs to it", window.event("event_done", "l", key="evt-3"), "evt-3 done")
        window.end()
        until(lambda: pollers() == [])
    # W8: resumed in another process
    events.clear()
    four = Window()
    check("W8 a session taken up in a new window polls again", [four.call(), until(lambda: owner() == ("a", four.pid))], [["brief", "wait"], True])
    # W10: the opening line of agy_launch.py
    four.end()
    until(lambda: pollers() == [])
    opening, hint = "kit-opening", "【kit】%s：你说第一句话之后，本窗口才开始接 Event。要一打开就接，用 AGY_WAIT=1 agy 启动。"
    events["evt-old"] = {"external_key": "evt-old", "labels": ["Event"], "properties": {"status": "open", "kind": "notice", "from_project": "sender",
                                                                                          "summary": "SUMMARY-evt-old", "created_at": 1}}
    five = Window()
    begun = five.hook("SessionStart", "o", lastUserInput=opening)["injectSteps"]
    got = five.hook("PreInvocation", "o", invocationNum=0, lastUserInput=opening)
    shown = got["injectSteps"][-1].get("errorMessage", {}).get("userMessage", "") if got else ""
    check("W10 the model is not called for it, and not asked to pass anything on", [got.get("terminationBehavior"), len(begun), ["用户还没看到" in str(step) for step in begun + got["injectSteps"]]],
          ["terminate", 1, [False] * 3])
    check("W10 the window shows the lane and the open Events itself", [shown.partition("\n")[0], "SUMMARY-evt-old  <evt-old>" in shown, "轮询器" in shown], [hint % "默认车道", True, False])
    check("W10 the model is told later that the line is done with", "不用回答" in got["injectSteps"][0].get("systemMessage", {}).get("systemMessage", ""), True)
    check("W10 the turn ends, and the lane stays free", [five.stop("o", terminationReason="TERMINAL_CUSTOM_HOOK"), pollers(), owner()], [None, [], None])
    texts = five.says("o")
    check("W10 with the first message it waits and has the lane", ["wait" in texts, until(lambda: owner() == ("o", five.pid))], [True, True])
    five.wait("o")
    if "evt-old" not in texts:   # the poller was slower than the hook: it wakes the session
        until(lambda: not five.waits()[0])
        texts += five.call("o")
    check("W10 it is told once of what was open before", [texts.count("evt-old"), five.call("o").count("evt-old")], [1, 0])
    five.end()
    until(lambda: pollers() == [])
    six = Window(DRSG_EVENT_LANES="sender")
    got = six.hook("PreInvocation", "o", invocationNum=0, lastUserInput=opening)
    check("W10 a session taken up again: the same, with its memory", [got.get("terminationBehavior"), told([step.get("systemMessage", {}).get("systemMessage", "") for step in got["injectSteps"]]),
          got["injectSteps"][-1].get("errorMessage", {}).get("userMessage", "").splitlines()[:1], pollers()], ["terminate", ["brief"], [hint % "车道 sender"], []])
    six.end()
    events.clear()
    seven = Window(AGY_WAIT="1")
    seven.hook("SessionStart", "p", lastUserInput=opening)
    polls, got = until(lambda: owner() == ("p", seven.pid)), seven.hook("PreInvocation", "p", invocationNum=0, lastUserInput=opening)
    check("W10 AGY_WAIT=1: the model is called and waits at once", [polls, got.get("terminationBehavior"), told([step.get("systemMessage", {}).get("systemMessage", "") for step in got["injectSteps"]])],
          [True, None, ["wait"]])
    seven.end()
    until(lambda: pollers() == [])
    four = Window()
    four.call()
    until(lambda: owner() == ("a", four.pid))
    # W9: the one authorized commit
    for args in (("init", "-q", "-b", "main"), ("config", "user.name", "Test"), ("config", "user.email", "test@example.invalid"), ("commit", "-q", "--allow-empty", "-m", "first")):
        git(*args)
    open(P + "/new.txt", "w").write("new\n")
    parent = git("rev-parse", "HEAD")
    git("read-tree", "HEAD", GIT_INDEX_FILE=T + "/index")
    git("add", "new.txt", GIT_INDEX_FILE=T + "/index")
    tree = git("write-tree", GIT_INDEX_FILE=T + "/index")
    os.makedirs(HOME + "/.drsg-memory")
    os.mkdir(T + "/reviewer")
    json.dump({"reviewer": T + "/reviewer"}, open(HOME + "/.drsg-memory/commit-auth.json", "w"))
    post("evt-auth", kind="handoff", from_path=T + "/reviewer", summary="验收通过并授权提交：tree " + tree[:12], tree=tree, parent=parent, target_branch="main",
         files=["new.txt"], force_paths=[], message="feat: new")
    check("W9 another session and a sub-agent do not apply an authorization", [four.event("commit_auth_apply", *who, event_key="evt-auth").split(":")[0] for who in (("b",), ("c", "a"))]
          + [git("rev-parse", "HEAD")], ["ValueError", "FieldRejected", parent])
    check("W9 the owner does, with the text of the authorization", [four.event("commit_auth_apply", event_key="evt-auth").splitlines()[0], git("rev-parse", "HEAD^"), git("rev-parse", "HEAD^{tree}"),
          git("log", "-1", "--format=%B"), git("status", "--short", "new.txt")], ["commit_auth_apply completed", parent, tree, "feat: new", ""])
    check("W9 once", [four.event("commit_auth_apply", event_key="evt-auth").splitlines()[0] == "commit_auth_apply completed", git("rev-list", "--count", "HEAD")], [False, "2"])
    check("W9 a commit of its own still asks", four.tool("git commit -m x").get("decision"), "force_ask")
    log = MEM + "/logs/antigravity.log"
    check("W8 nothing was logged", open(log).read() if os.path.exists(log) else "", "")
finally:
    for window in windows:
        if window.child.poll() is None:
            window.child.kill()
    until(lambda: pollers() == [])
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
