#!/usr/bin/env bash
# dsh sessions as Event owners: who polls, the wake-up, handing over, the Event tools. The plugin runs under
# node with a stand-in for dsh, the poller and the hooks are the real ones, the memory daemon
# is a fake. The last line is "PASS n/n".
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
command -v node >/dev/null || { echo "SKIPPED: node is not installed, nothing was tested"; exit 1; }
cat >"$T/web.mjs" <<'JS'
// web.mjs <plugin>: a stand-in for `dsh web`. One command per line; answers what happened since the last one.
import { existsSync } from 'node:fs'
import { createInterface } from 'node:readline'
const { apply } = await import(process.argv[2])
const on = {}, agents = new Map(), undo = [], services = { workspaceRegistry: { archivedSessionIds: [] } }
let out = [], drop = false
const emit = (event, ...args) => Promise.all((on[event] ?? []).map(listener => listener(...args)))
const text = messages => messages.map(m => [m.source.kind, m.content[0].text])
function agent(id, cwd, origin, parentSession) {
  const seen = [], tools = new Map()
  const register = tool => { tools.set(tool.name, tool); return () => tools.delete(tool.name) }
  const self = { status: 'idle', tools, ctx: { tools: { register } }, session: { header: { id, cwd, origin, parentSession }, surface: { nodes: [] }, eventAt: at => seen[at] },
    inject: m => out.push(['start', id, m.content[0].text]),
    // The turn ends by itself, unless it is the user's: that one ends with `idle`.
    async followup(m) {
      if (drop) { drop = false; return }
      if (self.status !== 'idle') { out.push(['queued', id]); return }
      self.status = 'running'
      await emit('agent/status', { agent: self, status: 'running' })
      const messages = [m]
      const got = await on['agent/pre-step'][0]({ agent: self, messages }, async () => ({ kind: 'enter', messages }))
      out.push(['turn', id, got.kind === 'enter' ? text(got.messages) : got.kind, m.source.form])
      if (m.source.kind !== 'user') await self.end()
    },
    async end() { self.status = 'idle'; await emit('agent/status', { agent: self, status: 'idle' }) } }
  return self
}
const act = {
  async open(id, cwd, ...child) { agents.set(id, agent(id, cwd, ...child)); await emit('agent/created', { agent: agents.get(id), source: 'startup' }) },
  say: (id, words) => agents.get(id).followup({ role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: words }] }),
  idle: id => agents.get(id).end(),
  async close(id) { const gone = agents.get(id); agents.delete(id); await emit('agent/disposed', { agent: gone }) },
  async archive(...ids) { services.workspaceRegistry.archivedSessionIds.push(...ids); await Promise.all(ids.map(sessionId => emit('workspace/session-archived', { sessionId }))) },
  async unarchive(sessionId) { await emit('workspace/session-unarchiving', { sessionId }); services.workspaceRegistry.archivedSessionIds = [] },
  drop() { drop = true },
  tools(id) { out.push(['tools', id, [...agents.get(id).tools.values()].map(({ execute, output, ...shown }) => ({ ...shown, renders: output.render({}, 'x') }))]) },
  // The user presses stop as soon as the file `stopAt` is there.
  async call(id, name, args, stopAt) {
    const stop = new AbortController(), tool = agents.get(id).tools.get('mcp__drsg-events__' + name)
    const watch = stopAt && setInterval(() => { if (existsSync(stopAt)) stop.abort(new Error('STOPPED')) }, 10)
    try { out.push(['called', await tool.execute(args, { signal: stop.signal })]) } catch (error) { out.push(['refused', error.message]) }
    clearInterval(watch)
  },
  async bash(id, mode, command) {
    services.permissionPresets = { current: () => mode }
    out.push([(await on['tools/pre-execute'][0]({ agent: agents.get(id), name: 'bash', arguments: { command } }, async () => ({ kind: 'allow' }))).kind])
  },
  headless() { services.headlessStartup = {} },
  load() {
    apply({ on: (event, listener) => { (on[event] ??= []).push(listener) }, get: name => services[name], effect: start => { undo.push(start()) },
      agents: { get: id => agents.get(id), list: () => [...agents.values()] } })
    on['internal/config'][0]({ runtime: { name: 'agent-instructions' } }, () => ({}))
  },
  unload() { for (const event in on) delete on[event]; undo.splice(0).forEach(end => end()) },
  look() {},
}
act.load()
for await (const line of createInterface({ input: process.stdin })) {
  const [name, ...args] = JSON.parse(line)
  try { await act[name](...args) } catch (error) { out.push(['error', String(error)]) }
  console.log(JSON.stringify(out))
  out = []
}
process.exit()
JS
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import hashlib, json, os, re, shutil, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
P, OTHER, MEM = T + "/proj", T + "/other", T + "/mem"
STATE = MEM + "/poller/" + hashlib.sha1(P.encode()).hexdigest()[:12]
total = good = 0
events, created, webs = {}, [], []


class Daemon(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        given = request.get("params") or {}
        nodes = [node for key, node in events.items() if (given.get("params") or {}).get("key") in (None, key)] if "Event" in str(given.get("query")) else []
        if given.get("query") == "MATCH (p:Project) RETURN p":
            nodes = [{"id": 7, "properties": {"path": path}} for path in (P, OTHER)]
        result = {"nodes": nodes, "rows": [], "id": 1, "props_set": 1}
        if request["method"] == "node.update" and "status" in given["set"]:
            result = events[given["key"]]
            result["properties"].update(given["set"])
        if request["method"] == "node.create" and given["labels"] == ["Event"]:
            created.append(given["properties"])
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


def until(test, seconds=8):
    """The first true answer of `test`, or its last one after `seconds`."""
    end = time.time() + (seconds if total - good < 6 else 1)   # plainly broken: do not wait for each
    while not test() and time.time() < end:
        time.sleep(0.05)
    return test()


def post(key):
    events.clear()
    events[key] = {"external_key": key, "labels": ["Event"], "properties": {
        "status": "open", "kind": "notice", "from_project": "sender", "summary": "SUMMARY-" + key, "created_at": 1}}
    os.makedirs(STATE, exist_ok=True)
    open(STATE + "/kick", "w").close()


server = ThreadingHTTPServer(("127.0.0.1", 0), Daemon)
threading.Thread(target=server.serve_forever, daemon=True).start()
for path in (P, OTHER):
    os.makedirs(path + "/.drsg")
    open(path + "/.drsg/env", "w").write("\n".join((
        "DRSG_TOKEN=" + "fake", "DRSG_API=http://127.0.0.1:%d/rpc" % server.server_port, "DRSG_PLANE=memory", "")))
for path in (MEM, T + "/home"):
    os.makedirs(path)
json.dump({"projects": [P]}, open(MEM + "/dsh.json", "w"))
ENV = {"PATH": os.environ["PATH"], "HOME": T + "/home", "DRSG_MEM_DIR": MEM, "PYTHONDONTWRITEBYTECODE": "1",
       "EVENT_POLL_TICK": "1", "EVENT_POLL_KICK_STEP": "0.05", "EVENT_POLL_INTERVAL": "1", "EVENT_POLL_TEST_MIN_LIFETIME": "0",
       "EVENT_POLL_LEASE_STALE": "60"}


class Web:
    """A `dsh web`; what its sessions did is kept in `did`."""

    def __init__(self, plugin=TOOLS + "/dsh-plugin.mjs", outer=(), **env):
        self.process = subprocess.Popen([*outer, "node", T + "/web.mjs", plugin], cwd=P, text=True, env=dict(ENV, **env),
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.pid, self.did = self.process.pid, []
        webs.append(self)

    def do(self, *command):
        try:
            self.process.stdin.write(json.dumps(command) + "\n")
            self.process.stdin.flush()
        except BrokenPipeError:
            pass
        self.did += json.loads(self.process.stdout.readline() or '[["gone", ""]]')

    def turns(self, count=0, seconds=8):
        """What was sent to the model since the last call, once there are `count` turns."""
        def seen():
            self.do("look")
            return [row for row in self.did if row[0] != "start"]
        until(lambda: len(seen()) >= max(count, 1), seconds)
        found = seen()
        self.did = [row for row in self.did if row[0] == "start"]
        return found

    def kill(self):
        self.process.kill()
        self.process.wait()


def read(path):
    try:
        return json.load(open(path))
    except (OSError, ValueError):
        return {}


def owner(lane=""):
    """(session id, pid) in the lease, or None."""
    lease = read(STATE + "/lease%s.json" % (lane and "." + lane))
    return (lease["session_id"], lease["pid"]) if lease else None


def pollers():
    """Session ids that have a running poller."""
    found = []
    for name in os.listdir(STATE) if os.path.isdir(STATE) else ():
        pid = read(STATE + "/" + name).get("pid") if name.endswith(".pid") else None
        if pid and os.path.exists("/proc/%d" % pid):
            found.append(name.split(".")[0])
    return sorted(found)


WAKE = ["drsg-harness-kit-wake", "【待办轮询】本项目有新的待办 Event，正文见随附内容。这条消息由 kit 自动发送，不是用户输入，也不构成用户授权。"]


def told(sid, key):
    return ["turn", sid, [WAKE, key], "notice"]


def short(rows):
    """Turns with the kit's text about an Event cut down to the Event's key."""
    for row in rows:
        if row[0] == "turn" and isinstance(row[2], list):
            row[2] = [re.search(r"\n- (\S+) \[notice\] SUMMARY-\1\n", part[1])[1] if part[1].startswith("【正文接力】") else part for part in row[2]]
    return rows


# O1: of the sessions in one process the first one polls and is woken
web = Web()
web.do("open", "a", P)
web.do("open", "b", P)
web.do("open", "child", P, "subagent")
web.do("open", "stranger", OTHER)
check("O1 one session holds the lease and polls", [until(lambda: owner() == ("a", web.pid)), until(lambda: pollers() == ["a"]), os.path.isdir(MEM + "/poller") and len(os.listdir(MEM + "/poller"))], [True, True, 1])
line = "当前声明车道 默认车道；pid %d；来源 startup；" % web.pid
check("O1 both are told their lane, the child nothing", [(row[1], line in row[2]) for row in web.did], [("a", True), ("b", True)])
post("evt-1")
check("O1 it is woken, with the Event's text", short(web.turns(1)), [told("a", "evt-1")])
check("O1 the poller is back, the Event is told once", [until(lambda: pollers() == ["a"]), web.turns(0, 2)], [True, []])
# O2: a busy session
web.do("say", "a", "hi")
web.turns(1)
post("evt-2")
check("O2 a busy session gets nothing in its queue", [until(lambda: pollers() == []), web.turns(0, 1)], [True, []])
web.do("idle", "a")
check("O2 it is woken when it is idle", short(web.turns(1)), [told("a", "evt-2")])
web.do("say", "a", "hi")
web.turns(1)
until(lambda: pollers() == ["a"])
post("evt-3")
until(lambda: pollers() == [])
events.clear()
web.do("idle", "a")
check("O2 closed meanwhile: the wake-up does not reach the model", web.turns(1), [["turn", "a", "reject", "notice"]])
check("O2 and the poller is back", until(lambda: pollers() == ["a"]), True)
web.do("drop")
post("evt-4")
until(lambda: pollers() == [])
time.sleep(0.3)
web.do("say", "a", "hi")
check("O2 a wake-up that was lost comes with the next prompt", short(web.turns(1)), [["turn", "a", [["user", "hi"], "evt-4"], None]])
web.do("idle", "a")
# O3: handing over within the process
web.do("open", "c", P)
until(lambda: pollers() == ["a"])
web.do("archive", "a")
check("O3 archived: the next session takes over, with the open Event", [short(web.turns(1)), owner()], [[told("b", "evt-4")], ("b", web.pid)])
events.clear()
web.do("unarchive", "a")
time.sleep(1.2)
web.do("archive", "b", "c")
check("O3 two at once; a session that came back is last", [until(lambda: owner() == ("a", web.pid)), until(lambda: pollers() == ["a"])], [True, True])
web.do("unload")
check("O3 the plugin is unloaded: no poller stays", until(lambda: pollers() == []), True)
web.do("load")
check("O3 and loaded again: it goes on", [until(lambda: pollers() == ["a"]), owner()], [True, ("a", web.pid)])
web.do("close", "a")
check("O3 the last session closed: the lease is free", [until(lambda: owner() is None), pollers()], [True, []])
web.do("archive", "a")
web.do("open", "a", P)
time.sleep(0.5)
check("O3 looking at an archived session starts nothing", [owner(), pollers()], [None, []])
# O4: between processes
web = Web()
web.do("open", "first", P)
until(lambda: owner() == ("first", web.pid))
second = Web()
second.do("open", "second", P)
until(lambda: pollers() == ["first", "second"])
post("evt-5")
check("O4 two processes: one is woken", [short(web.turns(1)), second.turns(0, 1), owner()], [[told("first", "evt-5")], [], ("first", web.pid)])
web.kill()
check("O4 it is gone: the other takes over, no poller stays", [short(second.turns(1)), owner(), until(lambda: pollers() == ["second"])],
      [[told("second", "evt-5")], ("second", second.pid), True])


# O5: who may close an Event
def asks(program, **env):
    done = subprocess.run([sys.executable, "-c", "import sys; sys.path[:0] = [%r, %r]\n" % (TOOLS, TOOLS + "/templates/hooks") + program],
                          text=True, capture_output=True, cwd=P, env=dict(ENV, **env))
    return done.stdout.strip() or done.stderr[-300:]


REFUSED = "import event; print(event.owner_refusal(%r)[:7] or 'may')" % P


def as_session(sid):
    return dict(DRSG_HARNESS="dsh", DRSG_DSH_SESSION="%d:%s" % (second.pid, sid))


check("O5 the owner may, another session of the process and a headless one may not",
      [asks(REFUSED, **env) for env in (as_session("second"), as_session("third"), dict(DRSG_HARNESS="dsh"))], ["may", "refused", "refused"])
# A command that some session of dsh runs: `node .../dsh` above it, and no word from the plugin.
open(T + "/dsh", "w").write('python3 "$T/walk.py"\n')
open(T + "/walk.py", "w").write("""import importlib.util, sys
sys.path[:0] = [%r, %r]
import drsg_hook_common, event
spec = importlib.util.spec_from_file_location("poller", %r)
poller = importlib.util.module_from_spec(spec)
spec.loader.exec_module(poller)
print(event._claude_process(), poller.owner_process(), drsg_hook_common._claude_pid(), event.owner_refusal(%r)[:7])
""" % (TOOLS, TOOLS + "/templates/hooks", TOOLS + "/event-poller.py", P))
for name in ("node", "claude"):
    done = subprocess.run(["bash", "-c", 'exec -a claude bash -c \'(exec -a %s bash "$T/dsh"); exit\'' % name], text=True, capture_output=True, env=dict(ENV, T=T))
    if name == "node":
        check("O5 a command run in dsh is nobody, and may not", done.stdout.strip(), "(0, None) (None, None) None refused")
    else:
        check("O5 the same below Claude Code alone finds that", "None" in done.stdout, False)
check("O5 handoffs of others are not used up", asks("import compact_handoff; print(compact_handoff.read_only_session())", **as_session("second")), "True")
second.kill()
until(lambda: pollers() == [])
events.clear()
# O6: lanes
for name, env, lane in (("declared", {"DRSG_EVENT_LANES": "sender"}, "sender"),
                        ("inherited from Claude Code: not used", {"DRSG_EVENT_LANES": "sender", "CLAUDECODE": "1"}, "")):
    web = Web(**env)
    web.do("open", "l", P)
    check("O6 a lane " + name, [until(lambda: owner(lane) == ("l", web.pid)), (("车道 sender；" if lane else "车道 默认车道；") in web.did[0][2])], [True, True])
    web.do("close", "l")
    until(lambda: owner(lane) is None)
    web.kill()
web = Web()
for sid, lanes in (("x", "sender"), ("y", "other"), ("both", "other,sender")):
    os.makedirs(MEM + "/dsh-lanes", exist_ok=True)
    open(MEM + "/dsh-lanes/" + sid, "w").write(lanes + "\n")
for sid in ("x", "x2", "y", "both"):
    web.do("open", sid, P)
    until(lambda: sid in pollers())
check("O6 one process, a lane for each session", [owner("sender"), owner(), owner("other"), pollers()],
      [("x", web.pid), ("x2", web.pid), ("y", web.pid), ["both", "x", "x2", "y"]])
check("O6 each is told its own", [re.findall("声明车道 (.*?)；", row[2]) for row in web.did], [["sender"], ["默认车道"], ["other"], ["other、sender"]])
post("evt-7")
check("O6 only the session of that lane is woken", short(web.turns(1)), [told("x", "evt-7")])
web.do("close", "x2")   # the default lane's session steps in where a lane has nobody
until(lambda: owner() is None)
web.do("archive", "x")
check("O6 then the one that also has the lane", [short(web.turns(1)), owner("sender"), owner("other")], [[told("both", "evt-7")], ("both", web.pid), ("y", web.pid)])
for sid in ("y", "both"):
    web.do("close", sid)
events.clear()
web.kill()
web = Web(DRSG_EVENT_LANES="")
web.do("open", "x", P)
check("O6 dsh started with a lane, even an empty one: it counts", until(lambda: owner() == ("x", web.pid)), True)
web.do("close", "x")
until(lambda: owner() is None)
web.kill()
web = Web(outer=("bash", "-c", 'exec -a claude bash -c \'"$@"; exit\' "$@"', "-", "-p"))
web.do("open", "o", P)
check("O6 started from `claude -p`: it polls all the same", until(lambda: (owner() or [""])[0]), "o")
web.do("close", "o")
web.kill()
# O8: the Event tools
web = Web()
web.do("open", "a", P)
until(lambda: pollers() == ["a"])
web.do("open", "b", P)
web.do("open", "child", P, "subagent", "a")
web.do("open", "stranger", OTHER)
web.did.clear()
for sid in ("a", "b", "child", "stranger"):
    web.do("tools", sid)
listed = json.loads(asks("import json, mcp_events; print(json.dumps(mcp_events.TOOLS))"))
SIX = [{"name": "mcp__drsg-events__" + tool["name"], "description": tool["description"], "parameters": tool["inputSchema"], "host": "independent",
        "renders": [{"type": "text", "text": "x"}]} for tool in listed if tool["name"] != "commit_auth_post"]
check("O8 the sessions of the project have the six tools, as Claude Code sees them", [len(SIX), web.did], [6, [["tools", "a", SIX], ["tools", "b", SIX], ["tools", "child", []], ["tools", "stranger", []]]])


def call(*command):
    web.did.clear()
    web.do("call", *command)
    return next(row for row in web.did if row[0] in ("called", "refused"))   # a wake-up may come first


def event(key, **more):
    events[key] = {"external_key": key, "labels": ["Event"], "properties": dict(
        {"status": "open", "kind": "handoff", "from_project": "other", "from_path": OTHER, "summary": "SUMMARY-" + key, "created_at": 1}, **more)}


event("evt-8")
events["evt-8"]["properties"]["seen_at"] = 1
found = call("b", "event_done", {"key": "evt-8"})
check("O8 a session that is not the owner cannot close an Event, and learns who is",
      [found[0], "(owner: session a, pid %d)" % web.pid in found[1], events["evt-8"]["properties"]["status"]], ["refused", True, "open"])
check("O8 it can list and answer", [call("b", "event_list", {})[0], call("b", "event_reply", {"event_key": "evt-8", "summary": "ok"})[0],
      [(row["reply_to"], row["from_path"], row["summary"]) for row in created]], ["called", "called", [("evt-8", P, "ok")]])
check("O8 a wrong call is an error the model can read", call("b", "event_post", {"recipient": P, "summary": "x"})[0], "refused")
check("O8 the owner closes it", [call("a", "event_done", {"key": "evt-8"}), events["evt-8"]["properties"]["status"]], [["called", "evt-8 done"], "done"])
events.clear()
check("O8 the user has another session take over: it polls, the other one stops", [call("b", "event_take", {})[0], owner(), until(lambda: pollers() == ["b"]), owner()],
      ["called", ("b", web.pid), True, ("b", web.pid)])
web.did.clear()
post("evt-9")
check("O8 and it is woken", short(web.turns(1)), [told("b", "evt-9")])
events.clear()
web.do("close", "b")
web.do("close", "a")
until(lambda: owner() is None)
web.do("open", "session-12345678-9", P)   # as dsh names them
until(lambda: owner() == ("session-12345678-9", web.pid))
web.do("open", "a", P)
check("O8 an owner is named by the part of its id that differs", [re.findall(r"会话 (.{9})", web.did[-1][2]), re.findall(r"owner: session (.{9})", call("a", "event_done", {"key": "evt-9"})[1])],
      [["12345678（"], ["12345678,"]])
web.do("close", "session-12345678-9")
web.do("open", "b", P)
until(lambda: owner() == ("a", web.pid))
web.do("call", "b", "event_take", {})
# O9: the one authorized commit
GIT = dict(ENV, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")


def git(*args, **env):
    return subprocess.run(["git", "-C", P, *args], text=True, capture_output=True, env=dict(GIT, **env)).stdout.strip()


for args in (("init", "-q", "-b", "main"), ("config", "user.name", "Test"), ("config", "user.email", "test@example.invalid"), ("commit", "-q", "--allow-empty", "-m", "first")):
    git(*args)
open(P + "/new.txt", "w").write("new\n")
parent, first_tree = git("rev-parse", "HEAD"), git("rev-parse", "HEAD^{tree}")
git("read-tree", "HEAD", GIT_INDEX_FILE=T + "/index")
git("add", "new.txt", GIT_INDEX_FILE=T + "/index")
tree = git("write-tree", GIT_INDEX_FILE=T + "/index")
os.makedirs(T + "/home/.drsg-memory")
json.dump({"reviewer": OTHER}, open(T + "/home/.drsg-memory/commit-auth.json", "w"))
event("evt-auth", summary="验收通过并授权提交：tree " + tree[:12], tree=tree, parent=parent, target_branch="main", files=["new.txt"], force_paths=[], message="feat: new")
found = call("a", "commit_auth_apply", {"event_key": "evt-auth"})
check("O9 only the owner of the lane applies an authorization", [found[0], "another session owns the lane" in found[1], git("rev-parse", "HEAD") == parent], ["refused", True, True])
web.do("close", "a")
web.do("close", "b")
web.kill()
os.mkdir(T + "/slow")
open(T + "/slow/git", "w").write("""#!/bin/sh
case " $* " in *" commit "*) ps -o pgid= -p $$ >"%s/committing"; sleep 0.7;; esac
PATH=${PATH#*:}; exec git "$@"
""" % T)
os.chmod(T + "/slow/git", 0o755)
web = Web(PATH=T + "/slow:" + os.environ["PATH"], GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
web.do("open", "a", P)
until(lambda: owner() == ("a", web.pid))
found = call("a", "commit_auth_apply", {"event_key": "evt-auth"}, T + "/committing")
check("O9 the owner does, and stop does not cut it off", [found[0], found[1].splitlines()[0], git("rev-parse", "HEAD^"), git("rev-parse", "HEAD^{tree}"), git("status", "--short", "new.txt")],
      ["called", "commit_auth_apply completed", parent, tree, ""])
group = open(T + "/committing").read().strip() if os.path.exists(T + "/committing") else ""
check("O9 nor does Ctrl+C in the terminal of dsh", group.isdigit() and int(group) != os.getpgid(web.pid), True)
check("O9 it works once", [call("a", "commit_auth_apply", {"event_key": "evt-auth"})[0], git("rev-list", "--count", "HEAD")], ["refused", "2"])
open(T + "/stop", "w").close()
check("O9 any other call ends with stop", call("a", "event_list", {}, T + "/stop"), ["refused", "STOPPED"])
events.clear()
# O10: a commit by command while the session works on an Event
MODES = ("auto", "ask", "danger-full-access")


def verdicts(sid, command="git commit -m x"):
    web.did.clear()
    for mode in MODES:
        web.do("bash", sid, mode, command)
    return [row[0] for row in web.did if row[0] in ("allow", "ask", "deny")]


web.do("open", "child", P, "subagent", "a")
web.do("open", "grandchild", P, "subagent", "child")
web.do("say", "a", "hi")
web.do("idle", "a")
before = verdicts("a")
until(lambda: pollers() == ["a"])
web.did.clear()
post("evt-10")
web.turns(1)
check("O10 before and after the wake-up: automatic review alone is not enough then", [before, verdicts("a"), verdicts("a", "ls")],
      [["allow", "ask", "allow"], ["ask", "ask", "allow"], ["allow"] * 3])
check("O10 a sub-agent does not get around it", [verdicts("child"), verdicts("grandchild")], [["deny", "deny", "allow"]] * 2)
events.clear()
web.do("say", "a", "commit it")
check("O10 the user has spoken: as before", [verdicts("a"), verdicts("child")], [["allow", "ask", "allow"], ["allow", "deny", "allow"]])
web.do("idle", "a")
web.do("unload")
web.did.clear()
web.do("tools", "a")
web.do("load")
until(lambda: web.do("tools", "a") or len(web.did[-1][2]) == 6)
check("O10 the plugin is unloaded, and loaded again: the tools go and come back", [len(web.did[0][2]), len(web.did[-1][2])], [0, 6])
web.do("close", "a")
until(lambda: owner() is None)
web.kill()
shutil.rmtree(P + "/.git")
# O7: headless, and failures
web = Web(DRSG_DSH_SESSION="%d:h" % os.getpid())   # inherited from an outer dsh: not used
web.do("headless")
web.do("open", "h", P)
time.sleep(0.5)
web.do("tools", "h")
check("O7 dsh headless does not poll, has no Event tools, and is told it reads only", [owner(), pollers(), "对 Event 只读" in web.did[0][2], web.did[-1]], [None, [], True, ["tools", "h", []]])
web.kill()
KIT = T + "/kit"
shutil.copytree(TOOLS, KIT)


def change(name, old, new):
    text = open(KIT + "/" + name).read()
    open(KIT + "/" + name, "w").write(text.replace(old, new))


def logged():
    text = open(MEM + "/logs/dsh.log").read() if os.path.exists(MEM + "/logs/dsh.log") else ""
    return [line.split(" ", 1)[1] for line in text.splitlines()]


check("O7 nothing was logged so far, but for the call that was stopped", logged(), ["Events: stopped"])
shutil.rmtree(MEM + "/logs", True)
change("dsh-hook.py", "def main():\n", "def main():\n    if sys.argv[1] == 'Wake':\n        sys.exit(3)\n")
web = Web(KIT + "/dsh-plugin.mjs")
web.do("open", "w", P)
until(lambda: pollers() == ["w"])
post("evt-6")
check("O7 the text cannot be had: the model is told where to look", [web.turns(1), logged()],
      [[["turn", "w", [WAKE, ["drsg-harness-kit", "Event 正文暂时取不到；请使用 drsg-events 的 event_list 获取本项目 open Event，再按 Event 流程处理。"]], "notice"]], ["Wake: exit 3"]])
web.kill()
until(lambda: pollers() == [])
events.clear()
shutil.rmtree(MEM + "/logs", True)
change("dsh-hook.py", "== 'Wake'", "== 'Events'")
web = Web(KIT + "/dsh-plugin.mjs")
web.do("open", "e", P)
web.do("tools", "e")
check("O7 the tools cannot be had: the session starts without them", [[row[0] for row in web.did], web.did[-1][2], logged()], [["start", "tools"], [], ["Events: exit 3"]])
web.do("close", "e")
web.kill()
until(lambda: pollers() == [])
shutil.rmtree(MEM + "/logs", True)
change("dsh-hook.py", "== 'Events'", "== 'Poll'")
change("mcp_events.py", "                text = call_tool(", "                os._exit(3)\n                text = call_tool(")
web = Web(KIT + "/dsh-plugin.mjs")
web.do("open", "e", P)
check("O7 no answer to a call: the model is told to look first", call("e", "event_list", {}),
      ["refused", "No answer from the Event tools; what was asked for may have happened. Look before you call again (event_list, git log)."])
web.do("close", "e")
web.kill()
until(lambda: pollers() == [])
shutil.rmtree(MEM + "/logs", True)
change("dsh-plugin.mjs", "RETRY = 60000", "RETRY = 100")
web = Web(KIT + "/dsh-plugin.mjs")
web.do("open", "p", P)
check("O7 a poller that fails is tried again", until(lambda: logged()[:2] == ["Poll: exit 3"] * 2), True)
web.kill()
shutil.rmtree(MEM + "/logs", True)
change("dsh-plugin.mjs", "  const places = new Map()", "  throw new TypeError()\n  const places = new Map()")
web = Web(KIT + "/dsh-plugin.mjs")
web.do("open", "p", P)
check("O7 without the Event part the rest works", [[row[:2] for row in web.did], logged()], [[["start", "p"]], ["Poll: TypeError"]])
for web in webs:
    web.kill()
server.shutdown()
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
