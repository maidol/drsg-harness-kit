#!/usr/bin/env bash
# Projects on two machines that share one daemon. The second machine is a second
# memory directory with DRSG_HOST; both use the SAME project path, which is the
# case bare paths cannot tell apart.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
BIN="${DRSG_MEM_BIN:-$HOME/.drsg-memory/bin/drsg}"
[ -x "$BIN" ] || BIN="$(command -v drsg || true)"
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  echo "SKIP remote-projects: no drsg binary (set DRSG_MEM_BIN)"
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
import json, os, subprocess, sys, time, urllib.request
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


def rpc(method, **params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    request = urllib.request.Request(api, data=body, headers={
        "Content-Type": "application/json", "Authorization": "Bearer fake-token"})
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=5) as r:
        out = json.load(r)
    if "error" in out:
        raise RuntimeError(out["error"])
    return out["result"]


rpc("plane.create", name="memory")
app, reviewer = T + "/p/app", T + "/p/reviewer"
for path in (app, reviewer):
    os.makedirs(path + "/.drsg")
    with open(path + "/.drsg/env", "w") as f:
        f.write("DRSG_TOKEN=fake-token\nDRSG_API=%s\nDRSG_PLANE=memory\n" % api)


def env(machine, project):
    """The hub's variables, or those of the machine called `machine`."""
    out = {k: v for k, v in os.environ.items() if not k.startswith(("DRSG_", "CLAUDE", "EVENT_POLL"))}
    out.update(DRSG_MEM_DIR=T + "/mem-" + (machine or "hub"), CLAUDE_PROJECT_DIR=project, HOME=T,
               EVENT_POLL_OWNER_PID="0")
    if machine:
        out["DRSG_HOST"] = machine
    return out


def hook(name, machine, project, **data):
    done = subprocess.run([sys.executable, repo + "/tools/templates/hooks/" + name], text=True,
                          input=json.dumps(data), capture_output=True, env=env(machine, project), timeout=30)
    return json.loads(done.stdout)


def tool(machine, project, name, /, **args):
    call = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": args}}
    done = subprocess.run([sys.executable, repo + "/tools/mcp_events.py", project], text=True,
                          input=json.dumps(call) + "\n", capture_output=True, env=env(machine, project), timeout=30)
    result = json.loads(done.stdout)["result"]
    return result["content"][0]["text"], result["isError"]


def action(text):
    """What a refused post tells the model to do."""
    return json.loads(text.split(" ", 1)[1])["errors"][0]["action"]


def projects():
    rows = rpc("plane.cypher", plane="memory", query="MATCH (p:Project) RETURN key(p), p.path", params={})["rows"]
    return sorted(map(tuple, rows))


def event(key):
    return rpc("node.get", plane="memory", key=key)["properties"]


# 1. Both machines start a session in the same path.
hook("session_start.py", "", app, session_id="s-hub", source="startup")
hook("session_start.py", "", reviewer, session_id="s-rev", source="startup")
started = hook("session_start.py", "box", app, session_id="s-box", source="startup")
check("a project of its own for each machine", projects(),
      [("app", app), ("app@box", "box:" + app), ("reviewer", reviewer)])
check("the write-memory rule names the stored address",
      '`p.path = "box:%s"`' % app in started["hookSpecificOutput"]["additionalContext"], True)

# 2. The reviewer on the hub posts to the other machine; only that one gets it.
text, error = tool("", reviewer, "event_post", recipient="box:" + app, summary="do it", kind="handoff")
check("posted to the other machine", (text.split(" to ")[1], error), ("box:" + app, False))
key = text.split()[1]
check("the sender is stored with its bare path", event(key)["from_path"], reviewer)
check("the hub's project of that path has none", tool("", app, "event_list")[0], "no open events for " + app)
listed = "open   handoff  unseen         %s  do it" % key
check("the other machine lists it", tool("box", app, "event_list")[0], listed)
check("the sender can list it there", tool("", reviewer, "event_list", project="box:" + app)[0], listed)

# 3. The prompt hook and the session start on that machine show it, the hub's do not.
line = "- [handoff from reviewer] do it  <%s>" % key
shown = hook("session_start.py", "box", app, session_id="s-box2", source="startup")["systemMessage"]
check("session start shows it there", line in shown.splitlines(), True)
check("and not on the hub", key in json.dumps(hook("session_start.py", "", app, session_id="s-hub2", source="startup")), False)
prompted = hook("user_prompt.py", "box", app, session_id="s-box3", prompt="hello there")
check("the prompt hook shows it there", line in prompted.get("systemMessage", "").splitlines(), True)

# 4. The answer goes back without naming the recipient, and closes nothing.
text, error = tool("box", app, "event_reply", event_key=key, summary="done", kind="notice")
check("answered", (text.split(" to ")[1], error), (reviewer, False))
answer = event(text.split()[1])
check("the answer names its machine", (answer["from_path"], answer["from_project"], answer["reply_to"]),
      ("box:" + app, "app", key))
OTHER = ("RuntimeError: refused: %s is addressed to %s, not to %s; nothing was closed. Check the key. Only when the user explicitly "
         "asked to close that project's Event, retry with force (event_done force=true).")
reply = text.split()[1]
check("the hub's project of that path cannot close it", tool("", app, "event_done", key=key), (OTHER % (key, "box:" + app, app), True))
check("nor can the sender", tool("", reviewer, "event_done", key=key), (OTHER % (key, "box:" + app, reviewer), True))
check("nor the other machine one of the hub", tool("box", app, "event_done", key=reply), (OTHER % (reply, reviewer, "box:" + app), True))
check("nothing was written", [(event(k)["status"], "done_at" in event(k)) for k in (key, reply)], [("open", False)] * 2)
check("closed by the machine it was for", tool("box", app, "event_done", key=key), (key + " done", False))

# 4b. The same from a shell.
text, error = tool("", reviewer, "event_post", recipient="box:" + app, summary="wrong one", kind="notice")
key = text.split()[1]


def shell(*more):
    done = subprocess.run([sys.executable, repo + "/tools/event.py", "done", key, *more], text=True, capture_output=True,
                          env=env("", reviewer), cwd=T, timeout=30)
    return done.stdout, "is addressed to box:" in done.stderr, event(key)["status"]


check("a shell is refused too", shell(), ("", True, "open"))
check("unless it says --force", shell("--force"), (key + " done\n", False, "done"))

# 5. Bare paths on the joined machine: its own project, the hub's, or both.
text, error = tool("box", app, "event_post", recipient=reviewer, summary="to the hub", kind="notice")
check("a bare path only the hub has is the hub's", (text.split(" to ")[1], error), (reviewer, False))
text, error = tool("box", reviewer, "event_post", recipient=app, summary="which one", kind="notice")
check("a bare path both have is refused, with both spellings", (action(text), error),
      ("%s is a project on two machines: write box:%s or hub:%s" % (app, app, app), True))
text, error = tool("box", reviewer, "event_post", recipient="hub:" + app, summary="that one", kind="notice")
check("hub: names the daemon's machine", (text.split(" to ")[1], error), (app, False))
text, error = tool("box", app, "event_post", recipient=app, summary="me", kind="notice")
check("its own project is still no recipient", error, True)
rpc("node.create", plane="memory", key="tool@box", labels=["Project"], properties={"path": "box:%s/p/tool" % T})
text, error = tool("box", app, "event_post", recipient=T + "/p/tool", summary="next door", kind="notice")
check("a bare path only this machine has is its own", (text.split(" to ")[1], error), ("box:%s/p/tool" % T, False))
rpc("node.delete", plane="memory", key="tool@box")

# 6. The poller of each machine.
sys.path.insert(0, repo + "/tools")
ask = ("import importlib.util as u, json, os, sys; s = u.spec_from_file_location('p', sys.argv[1]); "
       "p = u.module_from_spec(s); s.loader.exec_module(p); "
       "seen = sorted(e['summary'] for e in p.open_events(sys.argv[2])); "
       "p.event_module().PLANE = 'none' if os.environ.get('DRSG_FAIL') else 'memory'; "
       "print(json.dumps([seen, p.check_interval()]))")


relay = ("import importlib.util as u, json, sys, time\n"
         "def load(n):\n s = u.spec_from_file_location('m', sys.argv[1] + n); m = u.module_from_spec(s); "
         "s.loader.exec_module(m); return m\n"
         "rows = load('/event-wake-relay.py').fetch_events(load('/event-poller.py'), sys.argv[2], [sys.argv[3]], time.monotonic() + 5)\n"
         "print(json.dumps([row['summary'] for row in rows]))")


def relayed(machine, project, key):
    """What a woken session is given of that Event."""
    done = subprocess.run([sys.executable, "-c", relay, repo + "/tools", project, key], text=True,
                          capture_output=True, env=env(machine, project), timeout=30)
    return json.loads(done.stdout)


def polled(machine, project, **extra):
    done = subprocess.run([sys.executable, "-c", ask, repo + "/tools/event-poller.py", project], text=True,
                          capture_output=True, env=dict(env(machine, project), **extra), timeout=30)
    return json.loads(done.stdout)


check("the poller there sees only its own", polled("box", app), [[], 60])
check("the poller here sees its own, every minute", polled("", reviewer), [["done", "to the hub"], 60])
check("the daemon does not say: look again soon", polled("", reviewer, DRSG_FAIL="1")[1], 60)
text, error = tool("", reviewer, "event_post", recipient="box:" + app, summary="wake up", kind="handoff")
woken = text.split()[1]
check("a woken session there gets the text, one here does not",
      [relayed("box", app, woken), relayed("", app, woken)], [["wake up"], []])
check("a set interval below that is kept", polled("", reviewer, EVENT_POLL_INTERVAL="20")[1], 20)

# 7. A recipient nobody has, and which projects belong to a machine.
text, error = tool("", reviewer, "event_post", recipient="/nowhere/app", summary="x")
check("a wrong path names the other machine's project", (action(text), error),
      ("no Project node with path /nowhere/app — the memory layer has never run a session there, so nothing "
       "can be addressed to it yet. Known on other machines: box:%s." % app, True))
os.environ.pop("DRSG_API", None)
import audit_deployment                                                     # noqa: E402
import project_registry                                                     # noqa: E402
for machine, want in (("", [app, reviewer]), ("box", [app]), ("other", [])):
    with open(T + "/env-" + (machine or "hub"), "w") as f:
        f.write("DRSG_TOKEN=fake-token\n" + ("DRSG_HOST=%s\n" % machine if machine else ""))
    check("registered projects of " + (machine or "the hub"),
          sorted(project_registry.known_projects(f.name, api, "memory")), want)
    os.makedirs(T + "/audit-" + (machine or "hub"))
    os.replace(f.name, T + "/audit-%s/env" % (machine or "hub"))
    check("and the audit takes the same", sorted(
        audit_deployment.get_known_projects(T + "/audit-" + (machine or "hub"), "127.0.0.1:" + port)[0]), want)

# 8. Without another machine nothing changes.
rpc("node.delete", plane="memory", key="app@box")
check("one machine keeps the long interval", polled("", reviewer)[1], 900)
print("PASS %d" % passed if not failed else "FAILED %d of %d" % (failed, passed + failed))
sys.exit(1 if failed else 0)
PY
