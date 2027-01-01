#!/usr/bin/env bash
# An Antigravity (agy) session on a machine that joined another one's daemon: woken by an
# Event of the other machine, it gets the file that came along, hands in a candidate,
# commits it once it is authorized, and goes on after the tunnel was cut. A process named
# agy runs the real hook, poller and MCP server; the daemon is a real one. DRSG_HOST is only
# in the env files, where setup.sh puts it. The last line is "PASS n/n".
set -u
unset CLAUDE_CONFIG_DIR CLAUDE_PROJECT_DIR CODEX_HOME DSH_HOME DRSG_MEM_DIR DRSG_API DRSG_HOST DRSG_HARNESS DRSG_EVENT_LANES DRSG_AGENT_SESSION CLAUDECODE EVENT_POLL_OWNER_PID
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="${DRSG_MEM_BIN:-$HOME/.drsg-memory/bin/drsg}"
[ -x "$BIN" ] || BIN="$(command -v drsg || true)"
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  echo "SKIP remote-agy: no drsg binary (set DRSG_MEM_BIN)"
  exit 0
fi
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
BIN="$BIN" TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import glob, json, os, re, socket, subprocess, sys, threading, time, urllib.request, uuid

T, TOOLS, TOKEN = os.environ["T"], os.environ["TOOLS"], uuid.uuid4().hex
HUB, BOX = T + "/hub", T + "/box"                      # the home directory of each machine
APP, REVIEWER, CLONE = T + "/work/app", T + "/work/reviewer", T + "/work/clone"   # APP is a project on both machines
total = good = 0


def check(name, got, want):
    global total, good
    total += 1
    good += got == want
    print("ok   " + name if got == want else "FAIL %s: got %r want %r" % (name, got, want), flush=True)


def until(test, seconds=10):
    """The first true answer of `test`, or its last one after `seconds`."""
    end = time.time() + (seconds if total - good < 4 else 1)   # plainly broken: do not wait for each
    while not test() and time.time() < end:
        time.sleep(0.05)
    return test()


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as stream:
        stream.write(text)


def read(path):
    with open(path) as stream:
        return stream.read()


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class Tunnel:
    """The SSH tunnel: passes connections to the daemon until it is cut."""

    def __init__(self, far):
        self.port, self.far = free_port(), far
        self.open()

    def open(self):
        self.server = socket.create_server(("127.0.0.1", self.port))
        threading.Thread(target=self.serve, args=(self.server,), daemon=True).start()

    def serve(self, server):
        while True:
            try:
                near, _ = server.accept()
                far = socket.create_connection(("127.0.0.1", self.far))
            except OSError:
                return
            for pair in ((near, far), (far, near)):
                threading.Thread(target=self.pump, args=pair, daemon=True).start()

    def pump(self, source, target):
        try:
            while True:
                data = source.recv(65536)
                if not data:
                    break
                target.sendall(data)
            target.shutdown(socket.SHUT_WR)
        except OSError:
            pass

    def cut(self):
        self.server.shutdown(socket.SHUT_RDWR)
        self.server.close()


def rpc(method, **params):
    request = urllib.request.Request("http://127.0.0.1:%d/rpc" % PORT, json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode(),
                                     {"Content-Type": "application/json", "Authorization": "Bearer " + TOKEN})
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=5) as response:
        out = json.load(response)
    if "error" in out:
        raise RuntimeError(out["error"])
    return out["result"]


def event(key):
    return rpc("node.get", plane="memory", key=key)["properties"]


def env(home, **more):
    return dict({"PATH": os.environ["PATH"], "HOME": home, "PYTHONDONTWRITEBYTECODE": "1", "GIT_CONFIG_NOSYSTEM": "1",
                 "EVENT_POLL_TICK": "1", "EVENT_POLL_KICK_STEP": "0.05", "EVENT_POLL_INTERVAL": "1", "EVENT_POLL_TEST_MIN_LIFETIME": "0"}, **more)


def git(where, *args):
    done = subprocess.run(["git", "-C", where, *args], text=True, capture_output=True, env=env(BOX))
    return done.stdout.strip() if done.returncode == 0 else "git failed: " + done.stderr.strip()


def hub(project, name, **given):
    """A tool call of a Claude Code session next to the daemon."""
    call = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": given}}
    done = subprocess.run([sys.executable, TOOLS + "/mcp_events.py", project], input=json.dumps(call) + "\n", text=True, capture_output=True,
                          env=env(HUB, CLAUDE_PROJECT_DIR=project, EVENT_POLL_OWNER_PID="0", DRSG_API="http://127.0.0.1:%d/rpc" % PORT, DRSG_HOST=""))
    return json.loads(done.stdout)["result"]["content"][0]["text"]


def key_of(text):
    found = re.search(r"evt-\S+", text)
    assert found, text
    return found.group()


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
    """One agy process on the joined machine, with one session."""

    def __init__(self, session):
        self.session = session
        self.child = subprocess.Popen(["agy", "-c", AGY, "--no-server"], executable=sys.executable, text=True, stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE, env=env(BOX), cwd=APP)

    def ask(self, kind, text=""):
        self.child.stdin.write(json.dumps([kind, text]) + "\n")
        self.child.stdin.flush()
        return json.loads(json.loads(self.child.stdout.readline()) or "null")

    def hook(self, name, **more):
        return self.ask("hook", json.dumps(dict({"hookEventName": name, "conversationId": self.session, "rootConversationId": self.session, "cwd": APP,
                                                 "transcriptPath": T + "/%s.jsonl" % self.session, "lastUserInput": "hello"}, **more)))

    def texts(self, name="PreInvocation", **more):
        """What a hook gives the model."""
        return "\n".join(step["systemMessage"]["systemMessage"] for step in self.hook(name, **dict({"invocationNum": 0}, **more)).get("injectSteps", []))

    def wait(self):
        """The model runs the waiting command."""
        call = {"id": "1", "name": "run_command", "args": {"CommandLine": "drsg-events-wait", "WaitMsBeforeAsync": 500}}
        self.ask("run", self.hook("PreToolUse", toolCall=call)["overwrite"]["CommandLine"])

    def waits(self):
        return self.ask("running")[-1]

    def event(self, name, **given):
        meta = {"antigravity.google/conversation_id": self.session, "antigravity.google/root_conversation_id": self.session}
        return self.ask("mcp", json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": given, "_meta": meta}}))[
            "result"]["content"][0]["text"]

    def end(self):
        self.child.stdin.close()
        self.child.wait()


def owner():
    """The session that holds the default lane on the joined machine."""
    for path in glob.glob(BOX + "/.drsg-memory/poller/*/lease.json"):
        try:
            return json.loads(read(path))["session_id"]
        except (OSError, ValueError):
            pass
    return None


PORT = free_port()
daemon = subprocess.Popen([os.environ["BIN"], "--db", T + "/memory.drsg", "serve", "--addr", "127.0.0.1:%d" % PORT], env=dict(os.environ, DRSG_TOKEN=TOKEN),
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
windows = []
try:
    def created():
        try:
            return rpc("plane.create", name="memory") is not None
        except OSError:
            return False

    end = time.time() + 10
    while not created() and time.time() < end:
        time.sleep(0.1)
    tunnel = Tunnel(PORT)
    for home in (HUB, BOX):
        write(home + "/.gitconfig", "[user]\n\tname = Example\n\temail = dev@example.invalid\n[init]\n\tdefaultBranch = main\n")
        write(home + "/.drsg-memory/commit-auth.json", json.dumps({"reviewer": REVIEWER}))
    joined = "DRSG_TOKEN=%s\nDRSG_API=http://127.0.0.1:%d/rpc\nDRSG_PLANE=memory\nDRSG_HOST=box\n" % (TOKEN, tunnel.port)
    write(T + "/seed/a.txt", "one\n")
    write(T + "/seed/.gitignore", ".drsg/\n")
    for args in (("init", "-q"), ("add", "-A"), ("commit", "-qm", "first")):
        git(T + "/seed", *args)
    git(T, "clone", "-q", "--bare", T + "/seed", T + "/up.git")
    for where in (APP, CLONE):
        git(T, "clone", "-q", T + "/up.git", where)
    write(BOX + "/.drsg-memory/env", joined)
    write(APP + "/.drsg/env", joined)
    write(REVIEWER + "/.drsg/env", "DRSG_TOKEN=%s\nDRSG_API=http://127.0.0.1:%d/rpc\nDRSG_PLANE=memory\n" % (TOKEN, PORT))
    write(BOX + "/.drsg-memory/antigravity.json", json.dumps({"projects": [APP]}))
    for key, address in (("reviewer", REVIEWER), ("app", APP)):
        rpc("node.create", plane="memory", key=key, labels=["Project"], properties={"path": address})

    # 1. The session begins: a project of its own, next to the hub's of the same path.
    one = Window("a")
    windows.append(one)
    begun = one.texts("SessionStart")
    check("the session is told the address of its project", '`p.path = "box:%s"`' % APP in begun, True)
    check("which is a project of its own", sorted(row[0] for row in rpc("plane.cypher", plane="memory", query="MATCH (p:Project) RETURN p.path", params={})["rows"]),
          sorted(["box:" + APP, APP, REVIEWER]))
    check("it has the lane", until(lambda: owner() == "a"), True)
    write(T + "/a.jsonl", '{"type": "USER_INPUT"}\n')
    one.texts()
    one.wait()

    # 2. An Event for each of the two; only its own wakes it.
    near = key_of(hub(REVIEWER, "event_post", recipient=APP, summary="FOR-THE-HUB", kind="handoff"))
    write(REVIEWER + "/plans/plan.md", "do this\n")
    plan = key_of(hub(REVIEWER, "event_post", recipient="box:" + APP, summary="FOR-THE-BOX", kind="handoff", ref=REVIEWER + "/plans/plan.md"))
    check("an Event of the other machine ends the wait", until(lambda: not one.waits()), True)
    text = one.texts()
    check("it gets that Event, not the one for the hub's project", [plan in text, near in text, "event_fetch" in text], [True, False, True])
    one.wait()

    # 3. The plan, the candidate, the receipt.
    inbox = APP + "/.drsg/inbox/" + plan + "/plans/plan.md"
    check("it fetches the plan", [inbox in one.event("event_fetch", event_key=plan), os.path.exists(inbox) and read(inbox)], [True, "do this\n"])
    write(APP + "/a.txt", "one\ntwo\n")
    receipt = key_of(one.event("event_reply", event_key=plan, summary="please review", kind="handoff", candidate={"files": ["a.txt"]}))
    check("its answer comes from box", event(receipt)["from_path"], "box:" + APP)
    check("it closes its Event", one.event("event_done", key=plan), plan + " done")

    # 4. Reviewed in a clone over there, authorized, committed here.
    tree = re.search(r"候选 tree ([0-9a-f]{40})", event(receipt)["ref"]).group(1)
    hub(REVIEWER, "event_fetch", event_key=receipt, repo=CLONE)
    parent = git(APP, "rev-parse", "HEAD")
    grant = key_of(hub(REVIEWER, "commit_auth_post", recipient="box:" + APP, repo=CLONE, tree=tree, parent=parent, target_branch="main",
                       files=["a.txt"], force_paths=[], message="feat: two"))
    check("the authorization wakes it", [until(lambda: not one.waits()), grant in one.texts()], [True, True])
    one.event("commit_auth_apply", event_key=grant)
    check("it commits what was reviewed, once", [git(APP, "rev-parse", "HEAD^{tree}"), git(APP, "rev-parse", "HEAD^"), git(APP, "log", "-1", "--format=%B")],
          [tree, parent, "feat: two"])
    one.event("event_done", key=grant)
    one.wait()

    # 5. The tunnel is cut, and comes back.
    tunnel.cut()
    two = Window("b")
    windows.append(two)
    check("a session that begins without the tunnel is told so", "Restore the SSH tunnel" in two.texts("SessionStart"), True)
    two.end()
    late = key_of(hub(REVIEWER, "event_post", recipient="box:" + APP, summary="LATE", kind="notice"))
    time.sleep(3)   # three rounds of the poller
    check("the one that was there goes on waiting", one.waits(), True)
    tunnel.open()
    check("and is woken when the tunnel is back", [until(lambda: not one.waits(), 20), late in one.texts()], [True, True])
finally:
    for window in windows:
        if window.child.poll() is None:
            window.end()
    until(lambda: not [path for path in glob.glob(BOX + "/.drsg-memory/poller/*/*.pid") if os.path.exists("/proc/%s" % json.loads(read(path)).get("pid"))])
    daemon.kill()
    daemon.wait()
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
