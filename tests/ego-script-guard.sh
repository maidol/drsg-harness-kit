#!/usr/bin/env bash
# ego_script_start runs only a script the reviewer approved: the approval is an Event in a real
# memory daemon, the reviewer is on its machine and the executor on another one. Every agent's
# hook is asked; at the end each rule is taken out of a copy and its case has to turn red.
# The last line is "PASS n/n".
set -u
unset CLAUDE_CONFIG_DIR CLAUDE_PROJECT_DIR CODEX_HOME DSH_HOME DRSG_MEM_DIR DRSG_HOST DRSG_API DRSG_PLANE DRSG_TOKEN
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="${DRSG_MEM_BIN:-$HOME/.drsg-memory/bin/drsg}"
[ -x "$BIN" ] || BIN="$(command -v drsg || true)"
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  echo "SKIP ego-script-guard: no drsg binary (set DRSG_MEM_BIN)"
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
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PORT="$PORT" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import hashlib, json, os, re, shutil, subprocess, sys, time, urllib.request

T, TOOLS, PORT = os.environ["T"], os.environ["TOOLS"], os.environ["PORT"]
API = "http://127.0.0.1:%s/rpc" % PORT
REVIEWER, PROJ, OTHER, PLAIN = T + "/reviewer", T + "/proj", T + "/other", T + "/plain"
HUB, BOX = T + "/home-hub", T + "/home-box"
total = good = 0
quiet = []   # while a mutant runs: the names of the cases that failed


def check(name, got, want):
    global total, good
    if mutant:
        if got != want:
            quiet.append(name)
        return
    total += 1
    good += got == want
    print("ok   " + name if got == want else "FAIL %s:\n     got  %r\n     want %r" % (name, got, want))


def put(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as stream:
        stream.write(text)


def rpc(method, **params):
    request = urllib.request.Request(API, json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode(),
                                     {"Content-Type": "application/json", "Authorization": "Bearer fake-token"})
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=5) as response:
        out = json.load(response)
    assert "error" not in out, out
    return out["result"]


def run(script, args, payload, home, cwd, **more):
    env = dict({"PATH": os.environ["PATH"], "HOME": home, "EVENT_POLL_OWNER_PID": "0", "PYTHONDONTWRITEBYTECODE": "1"}, **more)
    out = subprocess.run([sys.executable, kit + "/" + script] + args, input=json.dumps(payload) + "\n", text=True,
                         capture_output=True, cwd=cwd, env=env, timeout=40).stdout
    return json.loads(out) if out.strip() else {}


def tool(project, name, **args):
    """(text, refused) of an Event tool in a project: the reviewer's is on the daemon's machine, the others on `box`."""
    home = HUB if project == REVIEWER else BOX
    request = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": args}}
    result = run("mcp_events.py", [project], request, home, project)["result"]
    return result["content"][0]["text"], result["isError"]


def key(answer):
    assert not answer[1], answer
    return re.search(r"evt-\S+", answer[0]).group()


CLAUDE, CODEX = "mcp__robotgo-ego-script__ego_script_start", "mcp__robotgo_ego_script__ego_script_start"


def claude(source, project=PROJ, home=BOX, name=CLAUDE, script="ego-script-guard.py", **more):
    given = {"session_id": "s", "hook_event_name": "PreToolUse", "cwd": project + "/sub", "tool_name": name,
             "tool_input": {"request_id": "r", "source": source}}
    out = run(script, [], given, home, project, CLAUDE_PROJECT_DIR=project, **more).get("hookSpecificOutput", {})
    return out.get("permissionDecision"), out.get("permissionDecisionReason", "")


def says(source, **where):
    return claude(source, **where)[0]


def codex(event, source, cwd=PROJ + "/sub", home=BOX):
    given = {"session_id": "s", "hook_event_name": event, "cwd": cwd, "tool_name": CODEX, "tool_input": {"source": source}}
    out = run("codex-hook.py", [event], given, home, cwd).get("hookSpecificOutput", {})
    return out.get("permissionDecision") or out.get("decision", {}).get("behavior")


def agy(source, cwd=PROJ, home=BOX, **call):
    call = call or {"name": "call_mcp_tool", "args": {"ServerName": "robotgo_robotgo-ego-script", "ToolName": "ego_script_start",
                                                      "Arguments": {"source": source}}}
    out = run("agy-hook.py", [], {"hookEventName": "PreToolUse", "conversationId": "c", "cwd": cwd, "toolCall": call}, home, cwd)
    return out.get("decision"), sorted(out)


def dsh(source, cwd=PROJ):
    return sorted(run("dsh-hook.py", ["PreToolUse"], {"session_id": "s", "cwd": cwd, "tool_name": CLAUDE, "tool_input": {"source": source}}, BOX, cwd))


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


for path in (REVIEWER + "/sub", PROJ + "/sub", OTHER + "/sub", PLAIN + "/sub"):
    os.makedirs(path)
MEMORY = "DRSG_API=%s\nDRSG_PLANE=memory\nDRSG_TOKEN=fake-token\n" % API
for project, home, more in ((REVIEWER, HUB, ""), (PROJ, BOX, "DRSG_HOST=box\n"), (OTHER, BOX, "DRSG_HOST=box\n")):
    put(project + "/.drsg/env", MEMORY + more)
    put(home + "/.drsg-memory/env", MEMORY + more)
    put(home + "/.drsg-memory/commit-auth.json", json.dumps({"reviewer": "hub:" + REVIEWER}))
for agent in ("codex", "dsh", "antigravity"):
    put(BOX + "/.drsg-memory/%s.json" % agent, json.dumps({"projects": [PROJ]}))
rpc("plane.create", name="memory")
for path in (REVIEWER, "box:" + PROJ, "box:" + OTHER):
    rpc("node.create", plane="memory", key="project-" + path, labels=["Project"], properties={"path": path})
SCRIPT = "export default async () => {\n  return '中文'\n}\n"
put(REVIEWER + "/a.mjs", SCRIPT)
put(REVIEWER + "/b.mjs", "b()\n")
put(REVIEWER + "/c.mjs", "c()\n")
put(PROJ + "/mine.mjs", "mine()\n")
kit, mutant = TOOLS, None
TO = "box:" + PROJ

# A: before the reviewer said anything, and what is not for the guard
refused = claude(SCRIPT)
check("A1 a script nobody read", refused[0], "deny")
check("A1 the reason has its sum and says what to do", [sha(SCRIPT) in refused[1], "event_post" in refused[1]], [True, True])
check("A2 other tools", [says("x", name=name) for name in ("Bash", "mcp__robotgo-ego-script__ego_script_status")], [None] * 2)
check("A3 the reviewer's own session", says(SCRIPT, project=REVIEWER, home=HUB), None)

# B: the approval
posted = tool(REVIEWER, "event_post", recipient=TO, summary="脚本审核通过", kind="handoff", scripts=["a.mjs"])
approval = key(posted)
event = rpc("node.get", plane="memory", key=approval)["properties"]
check("B1 the Event names the sum and tells how to get the file", [event["scripts_approved"], sha(SCRIPT) in event["ref"], event["attached"]], [[sha(SCRIPT)], True, 1])
fetched = tool(PROJ, "event_fetch", event_key=approval)[0]
with open(fetched.split(" -> ")[-1].strip(), encoding="utf-8") as stream:
    check("B2 the executor gets that file", stream.read(), SCRIPT)


def approvals():
    check("B3 the approved script runs", claude(SCRIPT), ("allow", "审核方审过这份脚本。 The reviewer approved this script."))
    check("B4 without its last newline too", says(SCRIPT[:-1]), "allow")
    check("B5 one character more or less", [says(SCRIPT + " "), says(SCRIPT[1:]), says("\n" + SCRIPT)], ["deny"] * 3)
    check("B6 not in another project", says(SCRIPT, project=OTHER), "deny")


approvals()
tool(PROJ, "event_done", key=approval, force=True)
check("B7 still after the Event is closed", [rpc("node.get", plane="memory", key=approval)["properties"]["status"], says(SCRIPT)], ["done", "allow"])


# C: who may approve
def reviewer_only():
    for name, args in (("event_post", {"recipient": "hub:" + REVIEWER}), ("event_post", {"recipient": "box:" + OTHER})):
        text, error = tool(PROJ, name, summary="s %s" % args["recipient"], scripts=["mine.mjs"], **args)
        check("C1 the executor cannot approve: " + args["recipient"].split(":")[0], [error, "only the configured reviewer project approves scripts" in text], [True, True])


def forged():
    check("C2 an Event of another project with the same fields", says("mine()\n"), "deny")


reviewer_only()
rpc("node.create", plane="memory", key="evt-forged", labels=["Event"], properties={
    "status": "open", "kind": "handoff", "from_path": "box:" + OTHER, "created_at": int(time.time()), "summary": "s",
    "scripts_reviewed": "yes", "scripts_approved": [sha("mine()\n")]})
rpc("edge.create", plane="memory", src="evt-forged", dst="project-" + TO, type="NOTIFY")
forged()
sent = key(tool(PROJ, "event_post", recipient="hub:" + REVIEWER, summary="请审脚本", kind="handoff", attach=["mine.mjs"]))
inbox = tool(REVIEWER, "event_fetch", event_key=sent)[0].split(" -> ")[-1].strip()
key(tool(REVIEWER, "event_reply", event_key=sent, summary="脚本审核通过", scripts=[os.path.relpath(inbox, REVIEWER)]))
check("C3 a script of the executor, approved by a reply", says("mine()\n"), "allow")
check("C4 no such file, no sum", [tool(REVIEWER, "event_post", recipient=TO, summary="s", scripts=[what])[1] for what in ("none.mjs", "withdraw:12", "")], [True] * 3)

# D: withdrawn, and approved again
key(tool(REVIEWER, "event_post", recipient=TO, summary="两份", scripts=["b.mjs", "c.mjs"], attach=["b.mjs"]))
check("D1 two at once, one of them attached as well", [says("b()\n"), says("c()\n")], ["allow"] * 2)
key(tool(REVIEWER, "event_post", recipient=TO, summary="撤回", kind="notice", scripts=["withdraw:" + sha("b()\n")]))


def withdrawn():
    check("D2 a withdrawn script, also within one second; the other stays", [says("b()\n"), says("c()\n")], ["deny", "allow"])


withdrawn()
time.sleep(1.1)
key(tool(REVIEWER, "event_post", recipient=TO, summary="再审", scripts=["b.mjs"]))
check("D3 approved again", says("b()\n"), "allow")


# E: what cannot be checked does not run
def unchecked():
    bad = T + "/home-bad"
    shutil.rmtree(bad, ignore_errors=True)
    shutil.copytree(BOX, bad)
    put(bad + "/.drsg-memory/env", MEMORY.replace(PORT, "1") + "DRSG_HOST=box\n")
    check("E1 the daemon does not answer", says(SCRIPT, home=bad), "deny")
    check("E1 the other agents", [codex("PreToolUse", SCRIPT, home=bad), codex("PermissionRequest", SCRIPT, home=bad), agy(SCRIPT, home=bad)[0]], ["deny"] * 3)
    put(bad + "/.drsg-memory/env", MEMORY + "DRSG_HOST=box\n")
    os.unlink(bad + "/.drsg-memory/commit-auth.json")
    check("E2 no reviewer is named", says(SCRIPT, home=bad), "deny")
    check("E3 no source", says(None), "deny")


def own_daemon():
    # The project names a daemon of its own, which would approve anything.
    check("E4 DRSG_* of the session and of the project are not used",
          [says(SCRIPT, DRSG_API="http://127.0.0.1:1/rpc", DRSG_TOKEN="x", DRSG_HOST="y"), says("x", DRSG_HOST="", DRSG_PLANE="z")], ["allow", "deny"])


unchecked()
own_daemon()


# F: Codex, Antigravity, dsh
def codexes():
    check("F1 Codex refuses before the call", [codex("PreToolUse", "x"), codex("PreToolUse", SCRIPT)], ["deny", None])
    check("F1 and answers its question", [codex("PermissionRequest", "x"), codex("PermissionRequest", SCRIPT)], ["deny", "allow"])
    check("F2 a directory that is no project of the kit", codex("PreToolUse", SCRIPT, cwd=PLAIN), "deny")


def agies():
    check("F3 Antigravity", [agy("x"), agy(SCRIPT)], [("deny", ["decision", "reason"]), ("auto_approve", ["decision"])])
    check("F3 under the tool's own name", [agy("", name="mcp_x_ego_script_start", args={"source": source})[0] for source in ("x", SCRIPT)], ["deny", "auto_approve"])
    check("F4 in a directory that is no project of the kit", agy(SCRIPT, cwd=PLAIN)[0], "deny")
    check("F4 a call without arguments", agy("", name="call_mcp_tool", args={"ServerName": "x", "ToolName": "ego_script_start"})[0], "deny")


def broken_hook():
    run("agy-hook.py", [], {}, BOX, PROJ)
    call = {"name": "call_mcp_tool", "args": {"ToolName": "ego_script_start", "Arguments": {"source": SCRIPT}}}
    out = run("agy-hook.py", [], {"hookEventName": "PreToolUse", "toolCall": call}, BOX, PROJ)   # no conversationId: it fails at once
    check("F5 Antigravity's hook fails before the guard is asked", out.get("decision"), "deny")


codexes()
agies()
broken_hook()
check("F6 dsh", [dsh("x"), dsh(SCRIPT), dsh(SCRIPT, cwd=PLAIN)], [["deny"], [], ["deny"]])
kit = T + "/broken"
shutil.copytree(TOOLS, kit)
put(kit + "/ego-script-guard.py", "raise SystemExit(1)\n")
check("F7 the guard itself fails", [codex("PreToolUse", SCRIPT), codex("PermissionRequest", SCRIPT), agy(SCRIPT)[0], dsh(SCRIPT)], ["deny"] * 3 + [["deny"]])

# M: each rule taken out
MUTANTS = [
    ("any sum is approved", "ego-script-guard.py", "digests & set(found.get(\"scripts_approved\") or ())", "found.get(\"scripts_approved\")", approvals, "B5"),
    ("the last newline counts", "ego-script-guard.py", "(source, source + \"\\n\")", "(source,)", approvals, "B4"),
    ("an approval is for every project", "ego-script-guard.py", "WHERE p.path = $path AND e.", "WHERE p.path <> $path AND e.", approvals, "B3"),
    ("anyone approves", "ego-script-guard.py", "events.canon_path(found[\"from_path\"]) != reviewer", "False", forged, "C2"),
    ("the tool lets anyone approve", "mcp_events.py", "    if ev.address(proj) != _configured_reviewer():\n        why", "    if False:\n        why", reviewer_only, "C1"),
    ("a withdrawal is not read", "ego-script-guard.py", "set(found.get(\"scripts_withdrawn\") or ())", "set()", withdrawn, "D2"),
    ("within a second the approval wins", "ego-script-guard.py", "+ 0.5", "- 0.5", withdrawn, "D2"),
    ("a failure lets it run", "ego-script-guard.py", "        verdict = \"deny\", \"没能", "        verdict = None and \"没能", unchecked, "E1"),
    ("the session's own daemon is used", "ego-script-guard.py", "                os.environ[name] = value", "                os.environ.setdefault(name, value)\n                value", own_daemon, "E4"),
    ("Codex does not refuse", "codex-hook.py", "event == \"PreToolUse\" and decision == \"deny\"", "False", codexes, "F1"),
    ("Codex still asks", "codex-hook.py", "event == \"PermissionRequest\" and decision:", "False:", codexes, "F1"),
    ("Antigravity does not ask the guard", "agy-hook.py", "    if scripted(call):\n        direct", "    if False:\n        direct", agies, "F3"),
    ("Antigravity runs it after a failure", "agy-hook.py", "if scripted(call):\n            answer", "if False:\n            answer", broken_hook, "F5"),
]
for number, (name, path, old, new, cases, want) in enumerate(MUTANTS):
    mutant, kit = name, T + "/mutant-%d" % number
    shutil.copytree(TOOLS, kit)
    with open(kit + "/" + path, encoding="utf-8") as stream:
        text = stream.read()
    found = text.count(old)
    put(kit + "/" + path, text.replace(old, new))
    del quiet[:]
    if name == "the session's own daemon is used":
        put(kit + "/" + path, text.replace(old, new).replace("os.environ.pop(name, None)", "pass"))
    cases()
    mutant = None
    check("M %s: %s turns red" % (name, want), [found, any(case.startswith(want) for case in quiet)], [1, True])
print("%s %d/%d" % ("PASS" if good == total else "FAIL", good, total))
sys.exit(good != total)
PY
