#!/usr/bin/env bash
# event-runner.py: an agent without kit hooks is started for each new Event. The
# daemon is a real throw-away one; the agent is a script that closes the Event
# through the MCP server, as a real one does.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
BIN="${DRSG_MEM_BIN:-$HOME/.drsg-memory/bin/drsg}"
[ -x "$BIN" ] || BIN="$(command -v drsg || true)"
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  echo "SKIP event-runner: no drsg binary (set DRSG_MEM_BIN)"
  exit 0
fi
T="$(mktemp -d)"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
DRSG_TOKEN=fake-token "$BIN" --db "$T/memory.drsg" serve --addr "127.0.0.1:$PORT" >"$T/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill "$DAEMON" 2>/dev/null; wait "$DAEMON" 2>/dev/null; rm -rf "$T"' EXIT
for _ in $(seq 1 50); do
  curl -sf -m 1 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break
  sleep 0.2
done
REPO="$REPO" T="$T" PORT="$PORT" python3 - <<'PY'
import atexit, glob, hashlib, json, os, signal, subprocess, sys, time, urllib.request
repo, T, port = os.environ["REPO"], os.path.realpath(os.environ["T"]), os.environ["PORT"]
api = "http://127.0.0.1:%s/rpc" % port
passed = failed = 0


def check(name, got, want):
    global passed, failed
    if got == want:
        passed += 1
        print("ok   " + name)
    else:
        failed += 1
        print("FAIL %s\n     got  %r\n     want %r" % (name, got, want))


def until(true, seconds=6):
    end = time.time() + seconds
    while time.time() < end:
        if true():
            return True
        time.sleep(0.05)
    return False


def rpc(method, **params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    request = urllib.request.Request(api, data=body, headers={
        "Content-Type": "application/json", "Authorization": "Bearer fake-token"})
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=5) as r:
        return json.load(r)["result"]


app, runs = T + "/app", T + "/runs"
os.makedirs(app + "/.drsg")
os.makedirs(runs)
state = T + "/mem/poller/" + hashlib.sha1(app.encode()).hexdigest()[:12]
with open(app + "/.drsg/env", "w") as f:
    f.write("DRSG_TOKEN=fake-token\nDRSG_API=%s\nDRSG_PLANE=memory\n" % api)
rpc("plane.create", name="memory")
rpc("node.create", plane="memory", key="app", labels=["Project"], properties={"path": app})
# The agent: notes how it was called, then does what the text of the Event says.
with open(T + "/agent.py", "w") as f:
    f.write('''import json, os, re, subprocess, sys, time
runs, server, text = sys.argv[1], sys.argv[2], sys.argv[-1]
number = len(os.listdir(runs))
def note(**more):
    with open("%s/.%d" % (runs, number), "w") as f:
        json.dump(dict(pid=os.getpid(), cwd=os.getcwd(), extra=sys.argv[3:-1], text=text, **more), f)
    os.rename("%s/.%d" % (runs, number), "%s/%d" % (runs, number))
key = re.search("evt-[a-z0-9-]+", text).group()
if "hang" in text:
    child = subprocess.Popen(["sleep", "30"])
    note(child=child.pid)
    time.sleep(30)
if "fail" in text:
    note()
    sys.exit(3)
call = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "event_done", "arguments": {"key": key}}}
done = subprocess.run([sys.executable, server, os.getcwd()], input=json.dumps(call) + "\\n", text=True, capture_output=True)
note(done=json.loads(done.stdout)["result"]["content"][0]["text"])
''')
env = {k: v for k, v in os.environ.items() if not k.startswith(("DRSG_", "CLAUDE", "EVENT_POLL"))}
env.update(DRSG_MEM_DIR=T + "/mem", HOME=T, EVENT_POLL_TICK="1", EVENT_POLL_INTERVAL="1", EVENT_POLL_TEST_MIN_LIFETIME="0")
RUNNER = [sys.executable, repo + "/tools/event-runner.py"]
AGENT = [sys.executable, T + "/agent.py", runs, repo + "/tools/mcp_events.py", "--flag"]


started = []


def start(*options, hangup=signal.SIG_DFL):
    started.append(subprocess.Popen(RUNNER + [app, *options, "--"] + AGENT, env=env, text=True,
                                    preexec_fn=lambda: signal.signal(signal.SIGHUP, hangup),
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT))
    return started[-1]


@atexit.register
def leave_nothing():
    """Also when this test ends early: agents run in process groups of their own."""
    for process in started:
        process.kill()
    for run in ran():
        try:
            os.killpg(run["pid"], signal.SIGKILL)
        except ProcessLookupError:
            pass


def stop(runner):
    runner.terminate()
    return [line.split(" ", 1)[1] for line in runner.communicate(timeout=4)[0].splitlines()]


def post(key, summary):
    rpc("node.create", plane="memory", key=key, labels=["Event"], properties={
        "summary": summary, "kind": "handoff", "status": "open", "created_at": int(time.time()), "from_project": "x"})
    rpc("edge.create", plane="memory", src=key, dst="app", type="NOTIFY")


def ran():
    return [json.load(open(path)) for path in sorted(glob.glob(runs + "/*"))]


def alive(pid):
    try:
        with open("/proc/%d/stat" % pid) as f:
            return f.read().rsplit(")", 1)[1].split()[0] != "Z"
    except OSError:
        return False


done = subprocess.run(["timeout", "5"] + RUNNER + [T, "--", "true"], env=env, text=True, capture_output=True)
check("R1 a directory that is no project", (done.returncode, done.stderr),
      (1, "ERROR: %s has no .drsg/env; run setup.sh --project %s first\n" % (T, T)))
done = subprocess.run(["timeout", "5"] + RUNNER + [app, "--", "no-such-agent"], env=env, text=True, capture_output=True)
check("R1 a command that is not there", (done.returncode, done.stderr), (1, "ERROR: no-such-agent is not a command here\n"))

# Another live session has the lease: nothing is started.
holder = subprocess.Popen(["sleep", "30"])
with open("/proc/%d/stat" % holder.pid) as f:
    born = int(f.read().rsplit(")", 1)[1].split()[19])
os.makedirs(state, exist_ok=True)
with open(state + "/lease.json", "w") as f:
    json.dump({"session_id": "other", "pid": holder.pid, "start": born, "bg": False, "updated": int(time.time())}, f)
post("evt-1", "first")
runner = start()
time.sleep(3)
check("R2 a session owns the Events: the agent is not started", ran(), [])
holder.kill()
holder.wait()
check("R2 it is gone: now it is", until(lambda: len(ran()) == 1), True)
first = ran()[0]
check("R3 in the project, with its own arguments first", [first["cwd"], first["extra"]], [app, ["--flag"]])
check("R3 the text about the Event comes last", first["text"].splitlines()[:2],
      ["【待办轮询】本项目有 1 条新的待办 Event（drsg-events）：", "- evt-1 [handoff] first"])
check("R3 it may close the Event", [first["done"], rpc("node.get", plane="memory", key="evt-1")["properties"]["status"]],
      ["evt-1 done", "done"])

# It goes on after a failure, and does not repeat what it has announced.
post("evt-2", "fail")
until(lambda: len(ran()) == 2)
time.sleep(2.5)
check("R4 one run for one Event", len(ran()), 2)
check("R4 nothing piles up for a hook it does not have", glob.glob(state + "/*.wake-relay.json"), [])
post("evt-3", "third")
check("R4 the next one is run after a failure", until(lambda: len(ran()) == 3), True)
time.sleep(0.5)
lease = json.load(open(state + "/lease.json"))
check("R5 the runner has the lease", lease["pid"], runner.pid)
check("R5 what it says", stop(runner), ["waiting for Events of " + app, "running " + sys.executable, "ended with 0",
      "running " + sys.executable, "ended with 3", "running " + sys.executable, "ended with 0"])
check("R5 nothing of it is left behind", sorted(name for name in os.listdir(state) if "runner" in name or name == "lease.json"), [])
rpc("node.update", plane="memory", key="evt-2", set={"status": "done"})

# An agent that hangs is stopped, with what it started.
post("evt-4", "hang")
runner = start("--minutes", "0.03")
until(lambda: len(ran()) == 4)
child = ran()[3]["child"]
check("R6 a run that takes too long is stopped", until(lambda: not alive(child)), True)
check("R6 and it says so", stop(runner)[-1], "stopped after 0.03 minutes")
rpc("node.update", plane="memory", key="evt-4", set={"status": "done"})
post("evt-5", "hang")
runner = start()
until(lambda: len(ran()) == 5)
child = ran()[4]["child"]
stop(runner)
check("R7 stopping the runner stops the agent", until(lambda: not alive(child), 3), True)
rpc("node.update", plane="memory", key="evt-5", set={"status": "done"})
post("evt-6", "hang")
runner = start()
until(lambda: len(ran()) == 6)
child = ran()[5]["child"]
runner.send_signal(signal.SIGHUP)
check("R8 so does closing its terminal", until(lambda: not alive(child), 3), True)
check("R8 and the lease is given back", until(lambda: not os.path.exists(state + "/lease.json"), 3), True)
rpc("node.update", plane="memory", key="evt-6", set={"status": "done"})
runner = start(hangup=signal.SIG_IGN)
until(lambda: os.path.exists(state + "/lease.json"))
runner.send_signal(signal.SIGHUP)
time.sleep(0.5)
check("R8 but not when nohup started it", runner.poll(), None)
print("PASS %d" % passed if not failed else "FAILED %d of %d" % (failed, passed + failed))
sys.exit(1 if failed else 0)
PY
