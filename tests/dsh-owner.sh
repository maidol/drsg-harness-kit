#!/usr/bin/env bash
# dsh sessions as Event owners: who polls, the wake-up, handing over, the Event tools, the lane menu. The plugin runs under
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
let out = [], drop = false, lane
const names = new Map()   // session -> its name
services.sessionTitle = { get: session => names.get(session), rename: (session, title) => names.set(session, { title }) }
const asked = new Map()   // session -> what settles its question
services.userQuestions = { ask: ({ agent, questions: [question], signal }) => new Promise((resolve, reject) => {
  const { id } = agent.session.header, closed = code => { asked.delete(id); reject(Object.assign(new Error('closed'), { code })) }
  out.push(['asked', id, question])
  signal.addEventListener('abort', () => closed('ASK_ABORTED'))
  asked.set(id, { closed, answer: item => { asked.delete(id); resolve({ answers: [{ id: question.id, ...item }] }) } })
}) }
// As in dsh: who registers with `prepend` comes first, and whoever does not call `next` ends it.
function listen(event, listener, { prepend } = {}, name) {
  if (event !== 'internal/listener') for (const heard of on['internal/listener'] ?? []) heard.call({ fiber: { runtime: { name } } }, event)
  on[event] ??= []
  on[event][prepend ? 'unshift' : 'push'](listener)
  return () => { on[event] = (on[event] ?? []).filter(other => other !== listener) }
}
function verdict(exec) {
  const [...rest] = on['tools/pre-execute']
  const next = async () => rest.length ? rest.shift()(exec, next) : { kind: 'allow' }
  return next()
}
let review, route
const emit = (event, ...args) => Promise.all((on[event] ?? []).map(listener => listener(...args)))
const text = messages => messages.map(m => [m.source.kind, m.content[0].text])
function agent(id, cwd, origin, parentSession) {
  const seen = [], tools = new Map()
  const register = tool => { tools.set(tool.name, tool); return () => tools.delete(tool.name) }
  const self = { status: 'idle', tools, ctx: { tools: { register } }, session: { header: { id, cwd, origin, parentSession }, surface: { nodes: [] }, eventAt: at => seen[at], ownEvents: () => seen, get seq() { return seen.length } }, seen,
    steer: m => out.push(['steered', id, m.content[0].text, m.source.kind]),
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
  answer: (id, selected, custom) => asked.get(id).answer({ selected, ...custom && { custom } }),
  dismiss: (id, code = 'ASK_CANCELLED') => asked.get(id).closed(code),
  async lane(id) { const { kind, text } = await lane.handler({ agent: agents.get(id) }); out.push(['lane', kind, text]) },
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
    out.push([(await verdict({ agent: agents.get(id), name: 'bash', arguments: { command } })).kind])
  },
  // Stands for the plugin of Auto review, which judges every call in its mode, and for any other one that listens.
  review() {
    review?.()
    review = listen('tools/pre-execute', async () => ({ kind: services.permissionPresets.current() === 'auto' ? 'reviewed' : 'seen' }), { prepend: true }, 'experimental-auto-review')
  },
  async may(id, mode, ...names) {
    services.permissionPresets = { current: () => mode }
    const got = []
    for (const name of names) got.push((await verdict({ agent: agents.get(id), name, arguments: {} })).kind)
    out.push(got)
  },
  // What the page gets for the label of a session. `later`: that many seconds from now on.
  async label(id, principal = 'owner', later = 0) {
    const now = Date.now
    Date.now = () => now() + later * 1000
    let body
    try {
      await route.handler({ url: '/drsg-kit/lane?session=' + id }, { writeHead() {}, end(text) { body = JSON.parse(text) } }, { principal: { kind: principal } })
    } finally { Date.now = now }
    out.push(['label', body.text, body.hint])
  },
  // A compaction: what the model is asked, then what dsh notes. `error`: it did not work.
  async compact(id, { error, command, purpose = 'compaction', summary = '' } = {}) {
    const requests = [], chunks = [], { session } = agents.get(id)
    const llm = { stream(options) {
      const [...rest] = on['llm/stream'] ?? []
      const next = () => rest.length ? rest.shift().call(llm, options, next)
        : (requests.push(options.messages.map(m => m.content[0].text)), (async function* () { yield 'chunk' })())
      return next()
    } }
    const messages = Object.freeze([{ role: 'user', content: [{ type: 'text', text: 'SUMMARIZE' }] }])
    for await (const chunk of llm.stream(Object.freeze({ purpose, sessionId: id, messages }))) chunks.push(chunk)
    if (!error) await emit('session/event', session, { type: 'compaction/summary', data: { summary: [{ type: 'reasoning', text: 'NOT-THIS' }, { type: 'text', text: summary }] } })
    await emit('session/event', session, { type: 'compaction/end', data: { sourceCommandId: command, error } })
    out.push(['compacted', requests, chunks])
  },
  // A turn is about to end. An event: what the user or the kit said, a tool that was called, or [what the model said].
  async stopping(id, turn, events, late) {
    const one = agents.get(id), stop = new AbortController()
    one.seen.push({ type: 'turn/start', data: { turn } })
    for (const [kind, text] of events) one.seen.push(kind === 'model' ? { type: 'assistant/message', data: { message: { id: 'm' + one.seen.length, content: [{ type: 'reasoning', text: 'x' }, { type: 'text', text }] }, stream: [] } }
      : kind === 'call' ? { type: 'tool/call', data: { callId: 'c', name: text, arguments: '{}' } }
      : { type: 'user/message', data: { source: { kind }, content: [{ type: 'text', text }] } })
    if (late) setTimeout(() => stop.abort(), 20)
    await emit('agent/turn-stopping', { agent: one, turn, signal: stop.signal })
  },
  // What dsh notes while a session works.
  async work(id, events) {
    for (const [type, data] of events) {
      agents.get(id).seen.push({ type, data, time: 1798300000000 })
      await emit('session/event', agents.get(id).session, { type, data })
    }
  },
  named(id, title) { if (title) names.set(agents.get(id).session, { title }); out.push(['name', names.get(agents.get(id).session)?.title]) },
  headless() { services.headlessStartup = {} },
  load() {
    apply({ on: (event, listener, options) => listen(event, listener, options, 'drsg-kit'), get: name => services[name], effect: start => { undo.push(start()) },
      inject: (names, start) => start({ commands: { register: command => { lane = command } }, effect: begin => { undo.push(begin()) },
        webServer: { register: given => { route = given; return () => { route = undefined } } } }),
      agents: { get: id => agents.get(id), list: () => [...agents.values()] } })
    on['internal/config'][0]({ runtime: { name: 'agent-instructions' } }, () => ({}))
  },
  unload() { for (const event in on) delete on[event]; undo.splice(0).forEach(end => end()); if (review) act.review() },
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
events, created, webs, ended = {}, [], [], []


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
        if request["method"] == "node.update" and "ended_at" in given["set"]:
            ended.append([given["key"], {name: value for name, value in given["set"].items() if name != "ended_at"}])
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


def post(key, summary=None):
    events.clear()
    events[key] = {"external_key": key, "labels": ["Event"], "properties": {
        "status": "open", "kind": "notice", "from_project": "sender", "summary": summary or "SUMMARY-" + key, "created_at": 1}}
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

second.kill()
until(lambda: pollers() == [])
gone = subprocess.Popen(["true"])
gone.wait()
late = subprocess.Popen([sys.executable, TOOLS + "/event-poller.py"], cwd=P, stdin=subprocess.PIPE, text=True, env=dict(
    ENV, CLAUDE_PROJECT_DIR=P, DRSG_HARNESS="dsh", DRSG_AGENT_SESSION="%d:late" % gone.pid, DRSG_EVENT_LANES=""))
late.stdin.write(json.dumps({"session_id": "late", "cwd": P, "hook_event_name": "Poll"}))
late.stdin.close()
until(lambda: late.poll() is not None, 5)
second = Web()
second.do("open", "second", P)
check("O4 a poller that starts when its dsh is gone ends, and the lane is free", [late.poll() is not None, until(lambda: owner() == ("second", second.pid))], [True, True])
late.kill()
late.wait()
if (owner() or [""])[0] == "late":   # when the check above is red, it alone
    os.remove(STATE + "/lease.json")
    until(lambda: owner() == ("second", second.pid))


# O5: who may close an Event
def asks(program, **env):
    done = subprocess.run([sys.executable, "-c", "import sys; sys.path[:0] = [%r, %r]\n" % (TOOLS, TOOLS + "/templates/hooks") + program],
                          text=True, capture_output=True, cwd=P, env=dict(ENV, **env))
    return done.stdout.strip() or done.stderr[-300:]


REFUSED = "import event; print(event.owner_refusal(%r)[:7] or 'may')" % P


def as_session(sid):
    return dict(DRSG_HARNESS="dsh", DRSG_AGENT_SESSION="%d:%s" % (second.pid, sid))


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
check("O5 a session that may own Events takes part in handoffs, a headless one only among its kind",
      [asks("import compact_handoff; print(compact_handoff.read_only_session())", **env) for env in (as_session("second"), dict(DRSG_HARNESS="dsh"))], ["False", "True"])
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
until(lambda: owner() == ("a", web.pid))   # a poller that runs may still wait for the lease
web.do("open", "b", P)
web.do("open", "child", P, "subagent", "a")
web.do("open", "stranger", OTHER)
web.did.clear()
for sid in ("a", "b", "child", "stranger"):
    web.do("tools", sid)
listed = json.loads(asks("import json, mcp_events; print(json.dumps(mcp_events.TOOLS))"))
SEVEN = [{"name": "mcp__drsg-events__" + tool["name"], "description": tool["description"], "parameters": tool["inputSchema"], "host": "independent",
        "renders": [{"type": "text", "text": "x"}]} for tool in listed if tool["name"] != "commit_auth_post"]
check("O8 the sessions of the project have the seven tools, as Claude Code sees them", [len(SEVEN), web.did], [7, [["tools", "a", SEVEN], ["tools", "b", SEVEN], ["tools", "child", []], ["tools", "stranger", []]]])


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
# O12: automatic review and the Event tools
SEVEN = ["mcp__drsg-events__" + name for name in ("event_list", "event_post", "event_reply", "event_fetch", "event_done", "event_take", "commit_auth_apply")]


def may(sid, mode, *names):
    web.do("may", sid, mode, *names)
    return web.did[-1]


for when in ("loaded after the kit", "loaded again"):
    web.do("review")
    check("O12 the reviewer, %s, does not judge the Event tools" % when, may("a", "auto", *SEVEN), ["allow"] * 7)
check("O12 it judges all else, also what only sounds like them", may("a", "auto", "write", "mcp__drsg-events__commit_auth_post", "mcp__other__event_post"), ["reviewed"] * 3)
check("O12 and tools of that name which the kit did not give", may("child", "auto", *SEVEN), ["reviewed"] * 7)
check("O12 in the other modes nothing is passed over", [may("a", mode, SEVEN[1]) for mode in ("ask", "danger-full-access")], [["seen"]] * 2)
web.do("unload")
web.did.clear()
web.do("tools", "a")
web.do("load")
until(lambda: web.do("tools", "a") or len(web.did[-1][2]) == 7)
check("O10 the plugin is unloaded, and loaded again: the tools go and come back", [len(web.did[0][2]), len(web.did[-1][2])], [0, 7])
check("O12 the kit loaded after the reviewer", [may("a", "auto", *SEVEN), may("a", "auto", "write")], [["allow"] * 7, ["reviewed"]])
web.do("close", "a")
until(lambda: owner() is None)
web.kill()
shutil.rmtree(P + "/.git")
# O11: the lane menu
def lanes_file(text, project=P):
    open(project + "/.drsg/lanes", "w").write(text)


def asks_next(*command):
    """The question that follows the command."""
    web.did.clear()
    web.do(*command)
    until(lambda: web.do("look") or [row for row in web.did if row[0] == "asked"])
    return next((row[2] for row in web.did if row[0] == "asked"), {})


def menu(question, *lanes, problem=""):
    return {"id": "lane", "header": "Event", "question": question, "detail": problem + "可以选几条，也可以填新的名字，多个用逗号隔开。", "multiSelect": True,
            "options": [{"label": label, "description": who} for label, who in lanes]}


def chosen(sid):
    path = MEM + "/dsh-lanes/" + sid
    return open(path).read() if os.path.exists(path) else None


def age(sid):
    """As if nobody had opened that session for years."""
    if chosen(sid) is not None:
        os.utime(MEM + "/dsh-lanes/" + sid, (1, 1))


def said(sid):
    """The lane lines the model gets with the user's next message."""
    web.did.clear()
    web.do("say", sid, "hi")
    row = next((row for row in web.did if row[0] == "turn"), ["", "", ""])
    web.do("idle", sid)
    return [re.findall("声明车道 .*?；|来源 .*?；|本会话不接 Event", part[1]) for part in row[2] if part[0] == "drsg-harness-kit" and "Event" in part[1]]


FIRST, FREE = "这个会话用哪条 Event 车道？跳过就用默认车道。", "空闲可用"
ALL = (("默认车道", FREE), ("alpha", FREE), ("beta", FREE))
lanes_file("beta\n# old\nalpha\n")
lanes_file("alpha\n", OTHER)
os.makedirs(P + "/sub")
until(lambda: pollers() == [])
for name in os.listdir(STATE):   # of the lanes above
    if name.startswith("lease.") and name.endswith(".json"):
        os.remove(STATE + "/" + name)
web = Web()
for sid, where, more in (("child", P, ("subagent",)), ("stranger", OTHER, ())):
    web.do("open", sid, where, *more)
check("O11 a sub-agent and another project are not asked", [row for row in web.did if row[0] == "asked"], [])
check("O11 a new session is asked for its lanes, also below the project", asks_next("open", "session-m1-long-id", P + "/sub"), menu(FIRST, *ALL))
web.do("tools", "session-m1-long-id")
check("O11 until then it owns nothing", [owner(), web.did[-1][2], [row[0] for row in web.did]], [None, [], ["asked", "tools"]])
check("O11 the default lane goes with no other", asks_next("answer", "session-m1-long-id", ["默认车道", "alpha"]), menu(FIRST, *ALL, problem="默认车道不能和别的车道一起选。"))
check("O11 nor does any name", asks_next("answer", "session-m1-long-id", ["alpha"], "a/b, c"), menu(FIRST, *ALL, problem="车道名只能用字母、数字、点、下划线和连字符：a/b。"))
web.do("answer", "session-m1-long-id", ["beta"], "new1，alpha")
until(lambda: chosen("session-m1-long-id"))
check("O11 its model is told with the first message, once", [said("session-m1-long-id"), said("session-m1-long-id")],
      [[["声明车道 alpha、beta、new1；", "来源 startup；"]], []])
check("O11 it has the lanes chosen, and the tools", [until(lambda: [owner(lane) for lane in ("alpha", "beta", "new1")] == [("session-m1-long-id", web.pid)] * 3), owner(), chosen("session-m1-long-id")],
      [True, None, "alpha,beta,new1\n"])
until(lambda: web.do("tools", "session-m1-long-id") or len(web.did[-1][2]) == 7)
check("O11 and the Event tools", len(web.did[-1][2]), 7)
HELD = "会话 m1-long-，pid %d，空闲时长未知" % web.pid
TAKEN = (("默认车道", FREE), ("alpha", HELD), ("beta", HELD), ("new1", HELD))
check("O11 the next one sees who has them", asks_next("open", "m2", P), menu(FIRST, *TAKEN))
sure = {"id": "lane", "header": "Event", "question": "车道 alpha（%s）有别的会话负责，这个会话会只读排队。继续？" % HELD, "options": [{"label": "继续"}, {"label": "重新选"}]}
check("O11 and is asked once more before it queues", [asks_next("answer", "m2", ["alpha"]), asks_next("answer", "m2", ["重新选"]), asks_next("answer", "m2", ["alpha"])],
      [sure, menu(FIRST, *TAKEN), sure])
web.do("answer", "m2", ["继续"])
check("O11 it queues", [until(lambda: "m2" in pollers()), owner("alpha")], [True, ("session-m1-long-id", web.pid)])
asks_next("open", "m3", P)
web.do("answer", "m3", [])
check("O11 skipped: the default lane", [until(lambda: owner() == ("m3", web.pid)), chosen("m3")], [True, "\n"])
AGAIN = "这个会话改用哪条 Event 车道？现在是 默认车道，跳过就不换。"
said("m3")
check("O11 /lane asks again", [asks_next("lane", "m3"), web.did[-1]], [menu(AGAIN, *TAKEN), ["lane", "success", None]])
web.do("lane", "m3")
check("O11 but not twice", web.did[-1], ["lane", "error", "已经在问了，先回答上面的问题。"])
age("x")
web.do("answer", "m3", [], "gamma")
check("O11 a new lane: the old one is free, the model is told once", [until(lambda: owner("gamma") == ("m3", web.pid)), owner(), said("m3"), said("m3")],
      [True, None, [["声明车道 gamma；", "来源 /lane；"]], []])
asks_next("lane", "m3")
web.do("answer", "m3", [])
until(lambda: chosen("m3") != "gamma\n", 3)
check("O11 skipped there: nothing changes", [owner("gamma"), chosen("m3"), said("m3")], [("m3", web.pid), "gamma\n", []])
check("O11 choices nobody used for long are forgotten", [chosen("x"), chosen("y")], [None, "other\n"])
web.do("close", "m3")
until(lambda: owner("gamma") is None)
age("m3")
web.did.clear()
web.do("open", "m3", P)
check("O11 opened again: not asked, the same lane", [until(lambda: owner("gamma") == ("m3", web.pid)), [row[0] for row in web.did], chosen("m3") and os.path.getmtime(MEM + "/dsh-lanes/m3") > 1], [True, ["start"], True])
asks_next("open", "m4", P)
web.do("dismiss", "m4")
check("O11 the question is closed: a session without Events", [said("m4"), "m4" in pollers(), chosen("m4")], [[["本会话不接 Event"]], False, None])
check("O11 /lane gives it a lane", asks_next("lane", "m4").get("question"), "这个会话改用哪条 Event 车道？现在没选，不接 Event，跳过就不换。")
web.do("answer", "m4", ["默认车道"])
until(lambda: owner() == ("m4", web.pid))
until(lambda: web.do("tools", "m4") or len(web.did[-1][2]) == 7)
check("O11 and the tools", [owner(), len(web.did[-1][2]), said("m4")], [("m4", web.pid), 7, [["声明车道 默认车道；", "来源 /lane；"]]])
web.do("archive", "m5")
web.did.clear()
web.do("open", "m5", P)
check("O11 an archived session is asked when it comes back", [web.did[:], asks_next("unarchive", "m5").get("question")], [[], FIRST])
web.do("unload")
check("O11 the plugin is loaded again: the question is, too", asks_next("load").get("question"), FIRST)
web.do("answer", "m5", [], "late")
check("O11 and counts", until(lambda: owner("late") == ("m5", web.pid)), True)
asks_next("open", "m6", P)
web.do("close", "m6")
web.do("answer", "m6", [], "ghost")
until(lambda: chosen("m6"), 3)
check("O11 a session closed meanwhile gets nothing", [owner("ghost"), chosen("m6")], [None, None])
asks_next("open", "m9", P)
asks_next("open", "m10", P)
web.do("dismiss", "m9", "PROVIDER_ERROR")
web.do("answer", "m10", [], "ended")
web.do("unload")
time.sleep(1.2)
until(lambda: chosen("m10"), 2)
check("O11 dsh ends while it asks: nothing begins", [chosen("m10"), owner("ended"), pollers()], [None, None, []])
web.do("close", "m9")
web.do("close", "m10")
web.do("load")
lanes_file("alpha\nbad name\n")
check("O11 a name in the file that cannot be one", asks_next("open", "m7", P).get("detail"), "invalid lane name on %s/.drsg/lanes:2可以选几条，也可以填新的名字，多个用逗号隔开。" % P)
web.do("lane", "stranger")
check("O11 /lane in another project", web.did[-1], ["lane", "error", "这个项目没有为 dsh 启用 kit。"])
until(lambda: {"m3", "m4", "m5"} <= set(pollers()))   # one that starts later would outlive the check below
web.kill()
until(lambda: pollers() == [])
web = Web(DRSG_EVENT_LANES="fixed")
web.do("open", "m8", P)
web.do("lane", "m8")
check("O11 dsh started with a lane: nobody is asked", [[row[0] for row in web.did], web.did[-1]], [["start", "lane"], ["lane", "error", "这个 dsh web 启动时已经用 DRSG_EVENT_LANES 定了车道，所有会话都用它。"]])
until(lambda: owner("fixed") == ("m8", web.pid))
# O13: the label in the page


def label(sid, *more):
    web.do("label", sid, *more)
    return web.did[-1][1:]


CHANGE = "输入 /lane 更换"
check("O13 the lane dsh was started with cannot be changed", label("m8"), ["lane:fixed", "启动 dsh web 时用 DRSG_EVENT_LANES 定的，不能在这里更换"])
web.kill()
until(lambda: pollers() == [])
web = Web()
for sid, answer in (("l1", ["alpha"]), ("l2", ["beta"]), ("l3", ["默认车道"])):
    asks_next("open", sid, P)
    web.do("answer", sid, answer)
until(lambda: owner("alpha") == ("l1", web.pid) and owner("beta") == ("l2", web.pid) and owner() == ("l3", web.pid))
check("O13 the lane, as the status line of Claude Code says it", [label("l1"), label("l3")], [["lane:alpha", CHANGE], ["lane:default", CHANGE]])
asks_next("open", "l4", P)
check("O13 not chosen", label("l4"), ["不接 Event", CHANGE])
asks_next("answer", "l4", ["alpha"], "gamma")
web.do("answer", "l4", ["继续"])
until(lambda: owner("gamma") == ("l4", web.pid))
check("O13 chosen: the page is told at once, and which lane it waits for", label("l4"), ["lane:alpha,gamma（alpha 排队）", CHANGE])
asks_next("open", "l5", P)
asks_next("answer", "l5", ["alpha"])
web.do("answer", "l5", ["继续"])
until(lambda: web.do("look") or [row for row in web.did if row[0] == "start"])
check("O13 it waits for all it has", label("l5"), ["lane:alpha（排队）", CHANGE])
web.do("close", "l1")
until(lambda: "l1" not in str(owner("alpha")) and owner("alpha"))
heir = owner("alpha")[0]
check("O13 a lane that became free: the label follows within seconds", label(heir, "owner", 11)[0], {"l4": "lane:alpha,gamma", "l5": "lane:alpha"}[heir])
web.do("open", "child", P, "subagent", "l2")
check("O13 no label: a sub-agent, no session, a visitor", [label("child"), label("nobody"), label("l2", "viewer")], [[None, None]] * 3)
os.makedirs(T + "/plain")
web.do("open", "plain", T + "/plain")
check("O13 nor a project without the kit", label("plain"), [None, None])
page = subprocess.run(["node", "--input-type=module", "-e", '''
import { readFileSync } from 'node:fs'
const dir = process.argv[1], pack = JSON.parse(readFileSync(dir + '/package.json')), out = []
const shown = []
let effect, slot, Lane
globalThis.document = { hidden: false }
globalThis.setInterval = (look, every) => { out.push(every); return 0 }
globalThis.fetch = async url => { out.push(url); return answer }
let answer = { ok: true, json: async () => ({ text: 'lane:a', hint: 'h' }) }
const react = { useState: () => [shown.at(-1) ?? null, value => shown.push(value)], useEffect: run => { effect = run }, createElement: (tag, props, text) => [tag, props.title, text] }
globalThis.window = { __ModuleLoader__: { load: plugin => {
  out.push(plugin.id === pack.name)
  plugin.factory(() => react).apply({ slots: { inject: (name, start) => { slot = name; start() }, register: (given, component) => { out.push(given.name === slot && slot); Lane = component } } })
} } }
await import(dir + pack.exports['./client'].slice(1))
await import(dir + pack.exports['.'].slice(1)).then(module => module.apply())
const look = async () => { Lane({ sessionId: 's 1' }); const stop = effect(); await new Promise(done => setTimeout(done)); out.push(Lane({ sessionId: 's 1' })); stop() }
await look()
answer = { ...answer, ok: false }
await look()
console.log(JSON.stringify(out))
''', TOOLS + "/dsh-lane-label"], capture_output=True, text=True)
ASKS = ["drsg-kit/lane?session=s%201", 3000]
check("O13 the page's code shows the answer next to the title, and nothing without one", json.loads(page.stdout or "[]") or page.stderr[-300:],
      [True, "conversation.session.header.actions", *ASKS, ["span", "h", "lane:a"], *ASKS, None])
web.kill()
until(lambda: pollers() == [])
# O14: compaction
HANDOFFS = T + "/home/.local/share/drsg/compact-handoffs/" + hashlib.sha256(P.encode()).hexdigest()
FIELDS = asks("import compact_handoff; print(compact_handoff.pre_compact_instructions(%r))" % P, DRSG_HARNESS="dsh")


def record(sid):
    return read("%s/%s.json" % (HANDOFFS, hashlib.sha256(sid.encode()).hexdigest()[:16]))


def compact(sid, **how):
    web.did.clear()
    web.do("compact", sid, how)
    return web.did[-1][1:]


def briefed(sid):
    """The kit's texts that go with the user's next message, by what they are."""
    web.did.clear()
    web.do("say", sid, "go on")
    web.do("idle", sid)
    return ["again" if "；来源 compact；" in part[1] else part[1] for part in web.did[-1][2]]


os.rename(P + "/.drsg/lanes", T + "/lanes")   # no menu: these sessions have the default lane
web = Web()
for sid in ("a", "b", "child"):
    os.makedirs(T + "/home/.dsh/sessions/--proj--/" + sid)
    open(T + "/home/.dsh/sessions/--proj--/%s/session.v4.jsonl.zstd" % sid, "w").close()
web.do("open", "a", P)
web.do("open", "b", P)
web.do("open", "child", P, "subagent", "a")
web.do("open", "stranger", OTHER)
check("O14 the summary is asked for the handoff fields, after all the rest",
      [compact("a", error="x"), "[handoff:next]" in FIELDS, "<!--" in FIELDS], [[[["SUMMARIZE", FIELDS]], ["chunk"]], True, False])
check("O14 no other request is changed", [compact("a", error="x", purpose="session-title"), compact("child", summary="CHILD"), compact("stranger", summary="OTHER")], [[[["SUMMARIZE"]], ["chunk"]]] * 3)
check("O14 a compaction that failed, or a sub-agent's, leaves nothing", [briefed("a"), os.path.exists(HANDOFFS)], [["go on"], False])
SUMMARY = "## 交接\n- 下一步要做的第一件事 [handoff:next]：WRITE-THE-TEST\n\n## Current Work\nSUMMARY-OF-A"
compact("a", command="cmd-1", summary=SUMMARY)
until(lambda: record("a"))
check("O14 the handoff is saved", [record("a").get(key) for key in ("summary", "trigger", "transcript_path", "owner")],
      [SUMMARY, "manual", T + "/home/.dsh/sessions/--proj--/a/session.v4.jsonl.zstd",
       {"pid": web.pid, "start": int(open("/proc/%d/stat" % web.pid).read().rsplit(")", 1)[1].split()[19]), "lanes": ["*"], "session": "a"}])
check("O14 the session gets its briefing again, once", [briefed("a"), briefed("a")], [["go on", "again"], ["go on"]])
compact("a", summary=SUMMARY)
check("O14 by itself, too", until(lambda: record("a").get("trigger") == "auto"), True)
WAITING = "仍有 %d 个其他活跃会话的交接未消费"


def begins(sid):
    web.did.clear()
    web.do("open", sid, P)
    text = web.did[-1][2]
    return ["SUMMARY-OF-A" in text, "WRITE-THE-TEST" in text, [n for n in (1, 2) if WAITING % n in text]]


compact("b", summary="SUMMARY-OF-B")
until(lambda: record("b"))
check("O14 while they are open, another session only learns that they are there", begins("c"), [False, False, [2]])
web.do("archive", "a")
until(lambda: (record("a").get("owner") or {}).get("closed"))
check("O14 archived: the next session has it, and the one after that does not", [begins("d"), begins("e"), record("a").get("consumed")], [[True, True, [1]], [False, False, [1]], True])
web.kill()
claude = subprocess.Popen(["sleep", "60"], env=ENV)   # not this test's own lanes
CLAUDE = "import compact_handoff; print(compact_handoff.prepare_handoff(%r, 'startup', {})[0])" % P
check("O14 dsh is gone: a session of Claude Code has the other one", "SUMMARY-OF-B" in asks(CLAUDE, EVENT_POLL_OWNER_PID=str(claude.pid)), True)
shutil.rmtree(HANDOFFS, True)
os.rename(T + "/lanes", P + "/.drsg/lanes")
web = Web()
web.do("open", "b", P)
compact("b", summary="SUMMARY-OF-B")
until(lambda: record("b"))
web.kill()
check("O14 one without Events keeps its handoff among its kind", [record("b").get("read_only"), "SUMMARY-OF-B" in asks(CLAUDE, EVENT_POLL_OWNER_PID=str(claude.pid)), "SUMMARY-OF-B" in asks(CLAUDE, DRSG_HARNESS="dsh")],
      [True, False, True])
shutil.rmtree(HANDOFFS, True)
claude.kill()
until(lambda: pollers() == [])
# O15: before a turn ends
os.rename(P + "/.drsg/lanes", T + "/lanes")
json.dump({"reviewer": OTHER}, open(MEM + "/commit-auth.json", "w"))
web = Web()
web.do("open", "a", P)
web.do("open", "child", P, "subagent", "a")
web.do("open", "stranger", OTHER)
NOTE = "【停下前提醒】这条消息由 kit 自动发送，不是用户输入，也不构成用户授权。"
AS_TEXT = ["model", '<mcp__drsg-events__event_list>{"status": "all"}</mcp__drsg-events__event_list>']
WAITS, POST = ["model", "测试被拦了，等审核方代跑。"], ["call", "mcp__drsg-events__event_post"]
turn = 0


def stopping(sid, *events, again=False, late=False):
    global turn
    turn += not again
    web.did.clear()
    web.do("stopping", sid, turn, events, late)
    return [row[1:] for row in web.did]


CALL = [["a", NOTE + "你把工具调用写成了文本，没有真正调用。请用真正的工具调用重发同一个调用。", "drsg-harness-kit"]]
ASK = [["a", NOTE + "你在等审核方协助，先用 event_post 发『请求协助：』，再停；如果只在等用户本人拍板，直接结束即可", "drsg-harness-kit"]]
check("O15 a tool call written as text: one reminder in a turn", [stopping("a", ["user", "hi"], AS_TEXT), stopping("a", AS_TEXT, again=True), stopping("a", AS_TEXT)], [CALL, [], CALL])
check("O15 waiting for the reviewer without having asked in this turn", [stopping("a", ["user", "hi"], WAITS), stopping("a", ["user", "hi"], ["model", "ok"], POST, WAITS), stopping("a", ["user", "hi"], WAITS)], [ASK, [], ASK])
check("O15 what the kit adds begins nothing new, a wake-up does", [stopping("a", ["user", "hi"], POST, ["drsg-harness-kit", "memory"], WAITS), stopping("a", POST, ["drsg-harness-kit-wake", "Event"], WAITS)], [[], ASK])
check("O15 nothing to say, or not to them", [stopping("a", ["user", "hi"], ["model", "done"]), stopping("child", AS_TEXT), stopping("stranger", AS_TEXT)], [[], [], []])
check("O15 the user pressed stop meanwhile", stopping("a", AS_TEXT, late=True), [])
web.do("close", "a")
until(lambda: owner() is None)
os.remove(MEM + "/commit-auth.json")
# O16: the name of a session
web.do("open", "a", P)
until(lambda: pollers() == ["a"])
post("evt-16", "验收通过：" + "甲" * 60)
web.turns(1)
until(lambda: pollers() == ["a"])
web.do("named", "a")
first = web.did.pop()
post("evt-17")
web.turns(1)
web.do("named", "a")
check("O16 one that began with an Event is named after it, and keeps the name", [first, web.did[-1]], [["name", "sender：验收通过：" + "甲" * 35]] * 2)
events.clear()
web.do("close", "a")
until(lambda: owner() is None)
web.do("open", "b", P)
web.do("named", "b", "mine")
web.did.pop()
until(lambda: pollers() == ["b"])
post("evt-18")
web.turns(1)
web.do("named", "b")
check("O16 a name that is there stays", web.did[-1], ["name", "mine"])
events.clear()
web.kill()
until(lambda: pollers() == [])
os.rename(T + "/lanes", P + "/.drsg/lanes")
lines = open(MEM + "/logs/dsh.log").read().splitlines(True)
check("O15 the stop button is the only thing in the log", [line.split(" ", 1)[1].strip() for line in lines if " Stop" in line or " Name" in line], ["Stop: stopped"])
open(MEM + "/logs/dsh.log", "w").writelines(line for line in lines if " Stop" not in line)
# O17: what a session did is written down when it is archived or gone
def part(text):
    return [{"type": "text", "text": text}]


def used(key, name, output, wrong=False, **given):
    return [["tool/call", {"callId": key, "name": name, "arguments": json.dumps(given)}],
            ["tool/result", {"message": {"toolCallId": key, "isError": wrong, "content": [{"type": "image"}] + part(output)}}]]


def turn_of(words, *more):
    return [["turn/start", {"turn": 1}], ["user/message", {"source": {"kind": "user"}, "content": part(words)}],
            ["assistant/message", {"message": {"id": "m", "content": part("ok " * 700)}, "stream": ["x"]}], *more]


def recorded(count):
    """What reached the memory, once there are `count` records, and none that is too many."""
    until(lambda: len(ended) >= count)
    time.sleep(0.4)
    found = ended[:]
    ended.clear()
    return found


settings = open(P + "/.drsg/env").read()
open(P + "/.drsg/env", "a").write("DRSG_L3_CHAT=openai\n")
os.mkdir(T + "/tmp")
web = Web(TMPDIR=T + "/tmp")
for sid, cwd, *more in (("a", P), ("b", P), ("idle", P), ("child", P, "subagent", "a"), ("stranger", OTHER)):
    web.do("open", sid, cwd, *more)
WORK = turn_of("do it", *used("1", "bash", "x" * 9000 + "\n[exit code: 2]", command="make all"), *used("2", "write", "ok", file_path="/p/a.md"),
               *used("3", "bash", 'Error: the user rejected tool "bash"', True, command="git push"))
web.do("work", "a", WORK + turn_of("long") * 25)
web.do("work", "idle", turn_of("read only")[1:])
web.do("work", "child", WORK)
web.do("work", "stranger", WORK)
web.do("archive", "a")
DID = {"files_touched": "a.md×1", "commands_run": "make all×1,git push×1", "tool_calls": 3, "tool_errors": 1, "tool_rejected": 1, "tool_errors_top": "Bash×1"}
check("O17 archived: files, commands and failures are in the memory", recorded(1), [["a", DID]])
rows = [json.loads(line) for line in open(P + "/.drsg/recall.jsonl")] if os.path.exists(P + "/.drsg/recall.jsonl") else []
check("O17 and the counts for each prompt", [[row["session"], row["prompt"], row["calls"], row["errors"], row["rejected"]] for row in rows if row["event"] == "tools"],
      [["a", hashlib.sha1(b"do it").hexdigest()[:16], 3, 1, 1]])
for sid in ("a", "idle", "child", "stranger"):
    web.do("close", sid)
check("O17 not twice, nor one that did nothing, a sub-agent or another project", recorded(0), [])
web.do("open", "a", P)
web.do("work", "a", WORK)
web.do("close", "a")
check("O17 one that went on is written down again", recorded(1), [["a", DID]])
web.do("work", "b", WORK)
web.do("close", "b")
web.kill()
check("O17 dsh ends at the same time: still written down", recorded(1), [["b", DID]])
check("O17 no copy is left behind, and L3 is not started", [os.listdir(T + "/tmp"), os.path.exists(P + "/.drsg/l3-spawn.log")], [[], False])
open(P + "/.drsg/env", "w").write(settings)
until(lambda: pollers() == [])
# O7: headless, and failures
web = Web(DRSG_AGENT_SESSION="%d:h" % os.getpid())   # inherited from an outer dsh: not used
web.do("headless")
web.do("open", "h", P)
time.sleep(0.5)
web.do("tools", "h")
check("O7 dsh headless does not poll, has no Event tools, and is told it reads only", [owner(), pollers(), "本会话不接 Event" in web.did[0][2], web.did[-1]], [None, [], True, ["tools", "h", []]])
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
change("dsh-hook.py", "def main():\n", "def main():\n    if sys.argv[1] == 'Lanes':\n        sys.exit(3)\n")
web = Web(KIT + "/dsh-plugin.mjs")
web.do("open", "n", P)
web.do("lane", "n")
time.sleep(0.3)
check("O7 the menu cannot be had: no Events, rather than those of the wrong lane", [["本会话不接 Event" in str(row[2]) for row in web.did[:1]], web.did[-1], pollers(), logged()],
      [[True], ["lane", "error", "列不出车道，原因见 ~/.drsg-memory/logs/dsh.log。"], [], ["Lanes: exit 3"] * 2])
check("O7 nor the label, and that is not tried again at once", [label("n"), label("n", "owner", 50), logged()], [[None, None], [None, None], ["Lanes: exit 3"] * 3])
web.kill()
os.remove(P + "/.drsg/lanes")
shutil.rmtree(MEM + "/logs", True)
shutil.copy(TOOLS + "/dsh-hook.py", KIT)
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
