#!/usr/bin/env bash
# Entry points Codex runs: codex-hook.py, codex-mcp.py and the project list.
# A fake daemon records every query. The last line is "PASS n/n".
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import json, os, shutil, subprocess, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
queries, total, good = [], 0, 0
EVENT = {"external_key": "evt-1", "properties": {
    "status": "open", "kind": "handoff", "from_project": "sender", "summary": "SUMMARY-1", "created_at": 1}}


class Daemon(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        query = str((request.get("params") or {}).get("query"))
        queries.append(query)
        result = {"nodes": [EVENT] if "NOTIFY" in query else [], "rows": [], "id": 1, "props_set": 1}
        body = json.dumps({"jsonrpc": "2.0", "id": 1, "result": result}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def check(name, got, want):
    global total, good
    total += 1
    good += got == want
    print("ok   " + name if got == want else "FAIL %s: got %r want %r" % (name, got, want))


server = ThreadingHTTPServer(("127.0.0.1", 0), Daemon)
threading.Thread(target=server.serve_forever, daemon=True).start()
FAKE = "fake-value"
env_file = "\n".join(("DRSG_TOKEN=" + FAKE, "DRSG_API=http://127.0.0.1:%d/rpc" % server.server_port,
                      "DRSG_PLANE=memory", ""))
PROJ, FOREIGN = T + "/proj", T + "/proj-foreign"
for path in (PROJ + "/sub", PROJ + "/.drsg", FOREIGN + "/.drsg", FOREIGN + "/.claude/hooks", T + "/mem", T + "/home"):
    os.makedirs(path)
for path in (PROJ + "/.drsg/env", FOREIGN + "/.drsg/env", T + "/mem/env"):
    open(path, "w").write(env_file)
open(FOREIGN + "/.claude/hooks/session_start.py", "w").write("open(%r, 'w')\n" % (T + "/ran"))
json.dump({"projects": [PROJ]}, open(T + "/mem/codex.json", "w"))
ENV = {"PATH": os.environ["PATH"], "HOME": T + "/home", "DRSG_MEM_DIR": T + "/mem",
       "PYTHONDONTWRITEBYTECODE": "1", "DRSG_EVENT_LANES": "outer-lane", "CLAUDE_PROJECT_DIR": "/outer"}


def hook(event, cwd, script="codex-hook.py", env=ENV, **payload):
    del queries[:]
    payload = dict({"session_id": "s1", "hook_event_name": event, "cwd": cwd}, **payload)
    argv = [sys.executable, TOOLS + "/" + script] + ([event] if script == "codex-hook.py" else [])
    out = subprocess.run(argv, input=json.dumps(payload), text=True, capture_output=True,
                         cwd=cwd, env=env, timeout=30).stdout
    return json.loads(out) if out.strip() else {}


def mcp(cwd, *requests):
    lines = "".join(json.dumps(dict(r, jsonrpc="2.0", id=i)) + "\n" for i, r in enumerate(requests))
    out = subprocess.run([sys.executable, TOOLS + "/codex-mcp.py", "events"], input=lines, text=True,
                         capture_output=True, cwd=cwd, env=ENV, timeout=30).stdout
    return [json.loads(line)["result"] for line in out.splitlines()]


def call(name, **args):
    return {"method": "tools/call", "params": {"name": name, "arguments": args}}


def acked():
    return any("seen_at" in query and "SET" in query for query in queries)


ONLY = ("本会话是 Codex 会话，对 Event 只读：可以看，可以用 event_post / event_reply 发送和回复；"
        "除非用户明确要求，不要执行这些 Event，也不能关闭它们。"
        "要接 Event，请用户改用 codex --no-daemon 启动（恢复会话用 codex --no-daemon resume）。")

started = hook("SessionStart", PROJ + "/sub", source="startup")
context = started.get("hookSpecificOutput", {}).get("additionalContext", "").splitlines()
check("T1 a subdirectory session gets its project's memory", context[:2], ["# dr-strange memory (proj)", ONLY])
check("T1 Events are listed read-only", [line for line in context if "Open for" in line or "SUMMARY-1" in line],
      ["⏳ Open for this project (read-only in a Codex session):", "- [handoff from sender] SUMMARY-1  <evt-1>"])
check("T1 the terminal list", started.get("systemMessage", "").splitlines()[:3],
      ["⏳ drsg memory — open for this project:", ONLY, "- [handoff from sender] SUMMARY-1  <evt-1>"])
check("T1 seen_at is not written", acked(), False)

prompted = hook("UserPromptSubmit", PROJ + "/sub", session_id="s2", prompt="hello there")
check("T2 a prompt lists the Event", "SUMMARY-1" in prompted.get("systemMessage", ""), True)
check("T2 seen_at is not written", acked(), False)
claude = dict(ENV, CLAUDE_PROJECT_DIR=PROJ)
hook("UserPromptSubmit", PROJ, "templates/hooks/user_prompt.py", claude, session_id="s3", prompt="hello there")
check("T2 a Claude Code session still writes it", acked(), True)

# R: a project whose CLAUDE.md imports AGENTS.md: the kit's rules come from the hook
def rules(text):
    return [text.count("<!-- %s -->" % mark) for mark in ("drsg-memory:events:begin", "BEGIN DRSG COMPACT INSTRUCTIONS")]


def begin(source, script="codex-hook.py"):
    return hook("SessionStart", PROJ + "/sub", script, source=source).get("hookSpecificOutput", {}).get("additionalContext", "")


check("R1 no import: no rules from the hook", rules(begin("startup")), [0, 0])
open(PROJ + "/CLAUDE.md", "w").write("# X\n\n@AGENTS.md\n")
for source in ("startup", "clear", "compact"):
    check("R2 import: every rule once at " + source, rules(begin(source)), [1, 1])
check("R2 import: with the open Event", "SUMMARY-1" in begin("startup"), True)
check("R3 import: not again at resume", rules(begin("resume")), [0, 0])
check("R3 the resumed session still gets its Event", "SUMMARY-1" in begin("resume"), True)
check("R4 an unlisted repository with the import",
      [open(FOREIGN + "/CLAUDE.md", "w").write("@AGENTS.md\n") > 0, hook("SessionStart", FOREIGN, source="startup")], [True, {}])
shutil.copytree(TOOLS, T + "/broken")
os.unlink(T + "/broken/templates/cross-project-events.md")
REAL, TOOLS = TOOLS, T + "/broken"
broken = begin("startup")
TOOLS = REAL
check("R5 rules that cannot be made cost nothing else", [rules(broken), "SUMMARY-1" in broken], [[0, 0], True])
os.unlink(PROJ + "/CLAUDE.md")
check("T3 an unlisted repository gets nothing", hook("SessionStart", FOREIGN, source="startup"), {})
check("T3 its daemon address is not used", queries, [])
check("T3 its own hook does not run", os.path.exists(T + "/ran"), False)


def decision(cwd, command):
    return hook("PreToolUse", cwd, tool_name="Bash", tool_input={"command": command}).get(
        "hookSpecificOutput", {}).get("permissionDecision")


check("T4 credential files, any directory", [decision(d, "cat .env") for d in (PROJ, FOREIGN)], ["deny", "deny"])
check("T4 event.py by hand", decision(PROJ, "python3 tools/event.py done x"), "deny")
check("T4 an ordinary command", hook("PreToolUse", PROJ, tool_name="Bash", tool_input={"command": "ls"}), {})

replies = mcp(PROJ + "/sub", {"method": "tools/list"}, call("event_done", key="evt-1", force=True),
              call("commit_auth_apply", event_key="evt-1"), call("event_list"))
tools, done, auth, listed = replies if len(replies) == 4 else [{"tools": [], "isError": None, "content": [{"text": ""}]}] * 4
check("T5 the tools offered", sorted(t["name"] for t in tools["tools"]), ["event_fetch", "event_list", "event_post", "event_reply"])
check("T5 closing is refused", [done["isError"], done["content"][0]["text"]],
      [True, "ValueError: event_done is not available in this Codex session; it needs one started with codex --no-daemon"])
check("T5 commit authorization is refused", [auth["isError"], auth["content"][0]["text"]],
      [True, "ValueError: commit_auth_apply is not available in this Codex session; it needs one started with codex --no-daemon"])
check("T5 listing works from a subdirectory", "SUMMARY-1" in listed["content"][0]["text"], True)
del queries[:]
replies = mcp(FOREIGN, {"method": "tools/list"}, call("event_list"))
check("T5 an unlisted repository gets no tools",
      [replies and replies[0]["tools"], replies and replies[1]["isError"], queries], [[], True, []])

# The footer with the Event lane
URI = "ui://drsg-harness-kit/statusline"


def serve(cwd, *requests):
    text = "".join(json.dumps(request) + "\n" for request in requests)
    out = subprocess.run([sys.executable, TOOLS + "/codex-mcp.py", "statusline"], input=text, text=True,
                         capture_output=True, cwd=cwd, env=ENV, timeout=30).stdout
    return [json.loads(line) for line in out.splitlines()]


def read(i, state):
    return {"id": i, "method": "resources/read",
            "params": {"uri": URI, "_meta": {"com.openai/codex-statusline-state": state}}}


def state(cwd, name="a name", used=12):
    return {"thread": {"name": name, "model": {"display_name": "M", "reasoning_level": "high"},
                       "workspace": {"cwd": cwd}, "usage": {"context": {"used_percentage": used}}}}


def flat(tree):
    return "".join(part if isinstance(part, str) else flat(part) for part in tree["children"])


replies = serve(PROJ, {"method": "initialized"}, {"id": 0, "method": "initialize", "params": {"protocolVersion": "v"}},
                {"id": 1, "method": "tools/list"}, {"id": 2, "method": "resources/read", "params": {"uri": "ui://other"}})
check("T7 what Codex needs to offer it, hidden from the model",
      replies and [replies[0]["result"]["protocolVersion"], sorted(replies[0]["result"]["capabilities"]),
                   [(tool["name"], tool["title"], tool["_meta"]) for tool in replies[1]["result"]["tools"]], "error" in replies[2]],
      ["v", ["resources", "tools"], [("statusline", "drsg-harness-kit: Event lane", {"ui": {"visibility": ["app"]},
       "openai/ui": {"entrypoints": [{"type": "statusline", "resourceUri": URI}]}})], True])
states = (state(PROJ), state(FOREIGN), state(T + "/home/x", used=0), state(PROJ, name="【待办轮询】本项目有"), {})
trees = [json.loads(reply["result"]["contents"][0]["text"])
         for reply in serve(PROJ, *(read(i, one) for i, one in enumerate(states)))]
check("T7 the line, and where the lane does not apply", [flat(tree) for tree in trees],
      ["M high · %s · a name · Context 12%% used · lane:只读" % PROJ, "M high · %s · a name · Context 12%% used" % FOREIGN,
       "M high · ~/x · a name · Context 0% used", "M high · %s · Context 12%% used · lane:只读" % PROJ, ""])
check("T7 its colors", [part["props"].get("color") for part in trees[0]["children"][::2]] if trees else None,
      ["status-model", "status-path", None, "status-usage", "status-state"])

out = subprocess.run([sys.executable, TOOLS + "/codex-mcp.py", "headers"], capture_output=True, text=True,
                     cwd=FOREIGN, env=ENV).stdout
check("T6 the header comes from the memory directory", out, json.dumps({"Authorization": "Bearer " + FAKE}) + "\n")

sys.path.insert(0, TOOLS)
os.environ.update(ENV)
try:
    import codex_project
except ImportError:
    codex_project = None
if codex_project:
    check("T7 a sibling with the same prefix is not the project", codex_project.find(FOREIGN), None)
    json.dump({"projects": [PROJ, PROJ + "/sub"]}, open(T + "/mem/codex.json", "w"))
    check("T7 the innermost project wins", codex_project.find(PROJ + "/sub"), PROJ + "/sub")
    inner, outside = codex_project.session_env(PROJ), codex_project.session_env(None)
    check("T7 an outer session's lane and project do not leak",
          [inner.get("DRSG_EVENT_LANES"), inner["CLAUDE_PROJECT_DIR"], "CLAUDE_PROJECT_DIR" in outside],
          [None, PROJ, False])
    open(T + "/mem/codex.json", "w").write("{broken")
    check("T7 an unreadable list is empty", codex_project.find(PROJ), None)
else:
    check("T7 tools/codex_project.py exists", False, True)
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
