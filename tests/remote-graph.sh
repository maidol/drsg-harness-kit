#!/usr/bin/env bash
# Code graphs of repositories on another machine: remote.py share-graph there, then
# graph_* and an Event's symbols here. `box` is a second home directory, ssh a stand-in
# that runs the command in the other home, the tunnel a forwarder that can be cut, and
# each graph daemon a small MCP server that knows one symbol of its own.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
BIN="${DRSG_MEM_BIN:-$HOME/.drsg-memory/bin/drsg}"
[ -x "$BIN" ] || BIN="$(command -v drsg || true)"
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  echo "SKIP remote-graph: no drsg binary (set DRSG_MEM_BIN)"
  exit 0
fi
T="$(cd "$(mktemp -d)" && pwd -P)"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
DRSG_TOKEN=fake-token "$BIN" --db "$T/memory.drsg" serve --addr "127.0.0.1:$PORT" >"$T/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill "$DAEMON" 2>/dev/null; wait "$DAEMON" 2>/dev/null; rm -rf "$T"' EXIT
for _ in $(seq 1 50); do
  curl -sf -m 1 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break
  sleep 0.2
done
REPO="$REPO" T="$T" PORT="$PORT" python3 - <<'PY'
import http.server, json, os, re, socket, subprocess, sys, threading, urllib.request
repo, T = os.environ["REPO"], os.environ["T"]
api = "http://127.0.0.1:%s/rpc" % os.environ["PORT"]
passed = failed = 0


def check(name, got, want):
    global passed, failed
    if got == want:
        passed += 1
        print("ok   " + name)
    else:
        failed += 1
        print("FAIL %s\n     got  %r\n     want %r" % (name, got, want))


def rpc(method, **params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    request = urllib.request.Request(api, data=body, headers={
        "Content-Type": "application/json", "Authorization": "Bearer fake-token"})
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=5) as r:
        return json.load(r)["result"]


class Graph(http.server.ThreadingHTTPServer):
    """A graph daemon: `describe` knows one symbol; every answer names the daemon."""
    daemon_threads = True

    def __init__(self, name, symbol, auth, port=0):
        self.title, self.symbol, self.auth = name, symbol, auth
        super().__init__(("127.0.0.1", port), Answer)
        threading.Thread(target=self.serve_forever, daemon=True).start()

    def stop(self):
        self.shutdown()
        self.server_close()


class Answer(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def say(self, code, body):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.say(200 if self.path == "/health" else 404, b"ok")

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.headers["Authorization"] != "Bearer " + self.server.auth:
            return self.say(401, b"")
        args = (body.get("params") or {}).get("arguments") or {}
        name = args.get("name", "")
        text = ("%s  Function  a.py:1-2  from %s, plane %s" % (name, self.server.title, args.get("plane"))
                if name == self.server.symbol else "no symbol matches `%s`" % name)
        self.say(200, json.dumps({"jsonrpc": "2.0", "id": 1, "result": {
            "content": [{"type": "text", "text": text}]}}).encode())


class Tunnel:
    """Accepts at `near` even when nothing is behind it, as ssh does."""
    def __init__(self, near, far):
        self.far, self.server = far, socket.create_server(("127.0.0.1", near))
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        while True:
            try:
                near = self.server.accept()[0]
            except OSError:
                return
            try:
                far = socket.create_connection(("127.0.0.1", self.far))
            except OSError:
                near.close()
                continue
            for a, b in ((near, far), (far, near)):
                threading.Thread(target=self.pump, args=(a, b), daemon=True).start()

    @staticmethod
    def pump(a, b):
        try:
            while (data := a.recv(65536)):
                b.sendall(data)
            b.shutdown(socket.SHUT_WR)
        except OSError:
            pass

    def cut(self):
        self.server.shutdown(socket.SHUT_RDWR)
        self.server.close()


def repository(machine, path, port, auth):
    """A digested repository, listed on its machine."""
    where = "%s/%s/%s" % (T, machine, path)
    os.makedirs(where, exist_ok=True)
    with open(where + "/.mcp.json", "w") as f:
        json.dump({"mcpServers": {"drsg-watch": {"url": "http://127.0.0.1:%d/mcp" % port,
                                                "headers": {"Authorization": "Bearer " + auth}}}}, f)
    with open("%s/%s/.drsg-memory/graphs" % (T, machine), "a") as f:
        f.write(where + "\n")
    return where


for machine in ("hub", "box"):
    os.makedirs("%s/%s/.drsg-memory" % (T, machine))
    os.symlink(repo + "/tools", "%s/%s/.drsg-memory/tools" % (T, machine))
with open(T + "/box/.drsg-memory/env", "w") as f:
    f.write("DRSG_HOST=box\n")
os.makedirs(T + "/bin")
open(T + "/ssh.log", "w").close()
with open(T + "/bin/ssh", "w") as f:
    f.write('#!/bin/sh\necho "$@" >> "%s/ssh.log"\n[ "$2" = hub ] || exit 255\nHOME="%s/hub" sh -c "$3"\n' % (T, T))
os.chmod(T + "/bin/ssh", 0o755)
# A start of a graph daemon on this machine must leave a trace.
with open(T + "/bin/drsg", "w") as f:
    f.write('#!/bin/sh\necho "$@" >> "%s/drsg.log"\nexit 1\n' % T)
os.chmod(T + "/bin/drsg", 0o755)


def env(machine, project):
    out = {k: v for k, v in os.environ.items() if not k.startswith(("DRSG_", "CLAUDE", "EVENT_POLL", "XDG_"))}
    out.update(HOME="%s/%s" % (T, machine), PATH=T + "/bin:" + os.environ["PATH"], CLAUDE_PROJECT_DIR=project,
               DRSG_TOKEN="fake-token", DRSG_API=api, DRSG_PLANE="memory", EVENT_POLL_OWNER_PID="0")
    if machine != "hub":
        out["DRSG_HOST"] = machine
    return out


def mcp(machine, server, name, args, project):
    call = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": args}}
    done = subprocess.run([sys.executable, "%s/tools/%s" % (repo, server), project], text=True, cwd=project,
                          input=json.dumps(call) + "\n", capture_output=True, env=env(machine, project), timeout=60)
    return json.loads(done.stdout)["result"]["content"][0]["text"]


def graph(machine, tool, **args):
    return mcp(machine, "codegraph-router.py", tool, args, T)


def remote(machine, *args, stdin=""):
    done = subprocess.run([sys.executable, repo + "/tools/remote.py", *args], text=True, input=stdin,
                          capture_output=True, env=env(machine, T), timeout=60)
    return (done.stdout + done.stderr).strip()


def post(machine, project, to, symbol, **more):
    """What the sender is told after the first line, or why it was refused."""
    posts.append(symbol)            # two equal Events in one second are one
    text = mcp(machine, "mcp_events.py", "event_post", dict(more, recipient=to, summary="look at %s, %d" % (symbol, len(posts)),
                                                            symbols=[symbol]), project)
    if not text.startswith("posted"):
        return "refused: " + json.loads(text.split(" ", 1)[1])["errors"][0]["code"]
    key = text.split()[1]
    hint = rpc("node.get", plane="memory", key=key)["properties"]["graph_hint"]
    lines = text.splitlines()
    check("the stored hint is the one reported", hint, lines[1])
    return "\n".join(lines[1:3])


posts = []
ours = Graph("hub's robotgo", "hub_only", "hub-secret")
theirs = Graph("box's robotgo", "box_only", "box-secret")
second = Graph("box's tool", "tool_only", "tool-secret")
hub_repo = repository("hub", "robotgo", ours.server_port, "hub-secret")
kit = repository("hub", "kit", ours.server_port, "hub-secret")
box_repo = repository("box", "work/robotgo", theirs.server_port, "box-secret")
box_tool = repository("box", "work/tool", second.server_port, "tool-secret")
plain, review = T + "/hub/plain", T + "/hub/review"
rpc("plane.create", name="memory")
for path in (plain, review):
    os.makedirs(path)
for key, path in (("robotgo", hub_repo), ("kit", kit), ("plain", plain), ("review", review),
                  ("robotgo@box", "box:" + box_repo), ("tool@box", "box:" + box_tool)):
    rpc("node.create", plane="memory", key=key, labels=["Project"], properties={"path": path})
table = "%-14s %-14s %-18s %s"
local = [table % ("repo", "plane", "address", "path"),
         table % ("robotgo", "robotgo", "127.0.0.1:%d" % ours.server_port, hub_repo),
         table % ("kit", "kit", "127.0.0.1:%d" % ours.server_port, kit)]
checked = "  (resolved against plane %s)"

# 1. One machine only: everything as it was.
check("one machine: the list", graph("hub", "graph_repos").splitlines(), local)
own = "# robotgo · plane robotgo\nhub_only  Function  a.py:1-2  from hub's robotgo, plane robotgo"
check("one machine: a question", graph("hub", "graph_describe", repo="robotgo", name="hub_only"), own)
check("one machine: symbols are looked up in the recipient's graph", post("hub", review, hub_repo, "hub_only"),
      "↳ graph first: context `hub_only` (plane robotgo)\n" + checked % "robotgo")
check("one machine: a wrong symbol is refused", post("hub", review, hub_repo, "box_only"), "refused: invalid_symbols")
check("one machine: a recipient without a graph, the sender's is used", post("hub", kit, plain, "hub_only"),
      "↳ graph first: context `hub_only` (plane kit)\n" + checked % "kit")

# 2. What share-graph and add-graph refuse.
check("no graph to share", remote("box", "share-graph", T, "--to", "hub"),
      "ERROR: %s has no code graph here; make one with codegraph.sh install --dir %s" % (T, T))
check("a machine that ssh does not reach", remote("box", "share-graph", box_repo, "--to", "nowhere"),
      "ERROR: nothing was shared: nowhere did not take the graph (ssh exit 255)")
check("add-graph by hand", remote("hub", "add-graph", stdin="{}"),
      "ERROR: add-graph is run by share-graph on the other machine")
check("sharing with itself", remote("hub", "share-graph", hub_repo, "--to", "hub").splitlines()[0],
      "ERROR: hub:%s is on this machine; share-graph is for another one" % hub_repo)
second.stop()
check("a daemon that is down is not shared", remote("box", "share-graph", box_tool, "--to", "hub"),
      "ERROR: the graph daemon of %s is not running; codegraph.sh start --dir %s" % (box_tool, box_tool))
second = Graph("box's tool", "tool_only", "tool-secret", second.server_port)
check("nothing was written", os.path.exists(T + "/hub/.drsg-memory/remote-graphs"), False)

# 3. Before it is shared: the Event goes out, unchecked, and not against the sender's graph.
check("not shared yet", post("hub", kit, "box:" + box_repo, "hub_only"),
      "↳ graph first: context `hub_only` — sender could not verify this address\n"
      "  ⚠ NOT checked against the graph: no graph of box:%s is shared with this machine; "
      "pass `plane` when the symbols are in a graph listed here" % box_repo)

# 4. Share.
said = remote("box", "share-graph", box_repo, "--to", "hub").splitlines()
near = int(re.search(r"-R 127\.0\.0\.1:(\d+):", said[-1]).group(1)) if "-R " in said[-1] else 0
check("shared", said, ["shared box:%s with hub; its token was sent, not shown" % box_repo,
      "keep this tunnel open here: ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 "
      "-R 127.0.0.1:%d:127.0.0.1:%d hub" % (near, theirs.server_port)])
check("a port that outgoing connections do not take", 20000 <= near < 30000, True)
check("the token is not on a command line", "secret" in open(T + "/ssh.log").read(), False)
kept = [os.path.join(d, f) for d, _, fs in os.walk(T + "/hub/.drsg-memory/remote-graphs") for f in fs]
check("one file, for the user only", [(os.path.basename(p), oct(os.stat(p).st_mode & 0o777)) for p in kept],
      [(".mcp.json", "0o600")])
other = remote("box", "share-graph", box_tool, "--to", "hub").splitlines()[-1]
check("another repository gets another port", "-R 127.0.0.1:%d:" % near in other, False)
check("sharing again keeps the port", remote("box", "share-graph", box_repo, "--to", "hub").splitlines(), said)

# 5. The tunnel is not up yet; then it is.
box_row = table % ("box:robotgo", "robotgo", "127.0.0.1:%d" % near, "box:" + box_repo)
down = "  (no answer — tunnel or daemon there is down)"
silent = ("ValueError: box:robotgo's graph does not answer: the SSH tunnel is down, or the graph daemon on box is "
          "not running (there: `codegraph.sh start --dir %s`)  (nothing was queried — this is not an empty result)" % box_repo)
listed = graph("hub", "graph_repos").splitlines()
check("the local rows did not change", listed[:3], local)
check("listed, without an answer", box_row + down in listed, True)
check("asked without a tunnel", graph("hub", "graph_describe", repo="box:robotgo", name="box_only"), silent)
tunnel = Tunnel(near, theirs.server_port)
check("listed", box_row in graph("hub", "graph_repos").splitlines(), True)
answer = "# box:robotgo · plane robotgo\nbox_only  Function  a.py:1-2  from box's robotgo, plane robotgo"
check("asked by name", graph("hub", "graph_describe", repo="box:robotgo", name="box_only"), answer)
check("asked by address", graph("hub", "graph_describe", repo="box:" + box_repo, name="box_only"), answer)
check("a bare name is the one on this machine", graph("hub", "graph_describe", repo="robotgo", name="hub_only"), own)
check("a bare name never leads to another machine", graph("hub", "graph_describe", repo="tool", name="tool_only"),
      "ValueError: no graph registered for 'tool' — known: robotgo, kit, " +
      ", ".join(line.split()[0] for line in listed[3:]))

# 6. Symbols of an Event for the other machine.
hint = "↳ graph first: context `%s` (plane robotgo%s)\n" + checked % "robotgo"
check("looked up in the recipient's graph", post("hub", kit, "box:" + box_repo, "box_only"), hint % ("box_only", ""))
check("not in the one of that name here", post("hub", kit, "box:" + box_repo, "hub_only"), "refused: invalid_symbols")
check("a named plane is the one here, and the reader is told where that is",
      post("hub", kit, "box:" + box_repo, "hub_only", plane="robotgo"), hint % ("hub_only", ", repo hub:" + hub_repo))
check("not the recipient's of that name", post("hub", kit, "box:" + box_repo, "box_only", plane="robotgo"),
      "refused: invalid_symbols")
check("a named plane that is only there", post("hub", kit, "box:" + box_repo, "tool_only", plane="tool").splitlines()[0],
      "↳ graph first: context `tool_only` (plane tool) — sender could not verify this address")
check("this machine is still looked up here", post("hub", review, hub_repo, "hub_only"), hint % ("hub_only", ""))
check("two projects of the joined machine use its own graphs", post("box", box_tool, "box:" + box_repo, "box_only"),
      hint % ("box_only", ""))
check("a report about one's own code says where to ask",
      post("box", box_repo, review, "box_only", plane="robotgo"), hint % ("box_only", ", repo box:" + box_repo))
check("which is a name the reader can use", graph("hub", "graph_describe", repo="box:" + box_repo, name="box_only"), answer)

# 7. The daemon behind the tunnel stops, gets another token, the tunnel is cut.
theirs.stop()
check("a tunnel without a daemon is no answer", box_row + down in graph("hub", "graph_repos").splitlines(), True)
check("asked", graph("hub", "graph_describe", repo="box:robotgo", name="box_only"), silent)
check("an Event still goes out, unchecked", post("hub", kit, "box:" + box_repo, "box_only"),
      "↳ graph first: context `box_only` (plane robotgo) — sender could not verify this address\n"
      "  ⚠ NOT checked against the graph: " + silent)
theirs = Graph("box's robotgo", "box_only", "new-secret", theirs.server_port)
check("another token", graph("hub", "graph_describe", repo="box:robotgo", name="box_only"),
      "ValueError: box:robotgo's graph refused the token: run `remote.py share-graph` for it again on box")
tunnel.cut()
check("the tunnel is cut", graph("hub", "graph_describe", repo="box:robotgo", name="box_only"), silent)
check("no daemon was started here", os.path.exists(T + "/drsg.log"), False)

# 8. Two of one name, and forgetting one.
twin = repository("box", "old/robotgo", theirs.server_port, "new-secret")
remote("box", "share-graph", twin, "--to", "hub")
check("two of one name are told apart by path",
      sorted(line.split()[0] for line in graph("hub", "graph_repos").splitlines()[3:]),
      sorted(["box:" + box_repo, "box:" + twin, "box:tool"]))
check("dropped", remote("hub", "drop-graph", "box:" + twin), "dropped box:%s; its tunnel can go too" % twin)
check("dropped twice", remote("hub", "drop-graph", "box:" + twin), "ERROR: box:%s is not shared with this machine" % twin)
check("the others stay", sorted(line.split()[0] for line in graph("hub", "graph_repos").splitlines()[3:]),
      ["box:robotgo", "box:tool"])
print("PASS %d" % passed if not failed else "FAILED %d of %d" % (failed, passed + failed))
sys.exit(bool(failed))
PY
