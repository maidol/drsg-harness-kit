#!/usr/bin/env bash
# The kit in Antigravity (agy): its configuration, agy-hook.py and agy-mcp.py. A fake daemon
# answers, and a process named agy runs the hooks. The last line is "PASS n/n".
set -u
unset CLAUDE_CONFIG_DIR CLAUDE_SKILLS_DIR CLAUDE_PROJECT_DIR CODEX_HOME DSH_HOME DRSG_MEM_DIR DRSG_HOST
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import json, os, re, shutil, subprocess, sys, threading, time, uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
asked, total, good = [], 0, 0
EVENT = {"external_key": "evt-1", "properties": {
    "status": "open", "kind": "handoff", "from_project": "sender", "summary": "SUMMARY-1", "created_at": 1}}


class Daemon(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def answer(self, body, **headers):
        self.send_response(200 if body else 202)
        for name, value in dict(headers, Content_Length=str(len(body))).items():
            self.send_header(name.replace("_", "-"), value)
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        query = str((request.get("params") or {}).get("query"))
        if self.path == "/mcp":
            asked.append((request["method"], self.headers.get("Authorization"), self.headers.get("Mcp-Session-Id")))
            if request["method"] == "refused":
                self.send_error(401)
            elif "id" not in request:
                self.answer(b"")
            elif request["method"] == "plain":
                self.answer(b'{"id": 3}', Content_Type="application/json")
            else:
                text = 'data: \nid: 0\nretry: 3000\n\ndata: {"id": %d, "result": "ü"}\n\n' % request["id"]
                self.answer(text.encode(), Content_Type="text/event-stream", Mcp_Session_Id="m1")
            return
        if "ended_at" not in str(request):   # agy_records.py writes at a time of its own
            asked.append(query)
        result = {"nodes": [EVENT] if "NOTIFY" in query else [], "rows": [], "id": 1, "props_set": 1}
        if query == "MATCH (p:Project) RETURN p":
            result["nodes"] = [{"properties": {"path": PROJ}}]
        if "f.summary, f.created_at" in query:
            result["rows"] = [[PROJ, "fact-1", "zebra deployment gotcha", 1, None]]
        self.answer(json.dumps({"jsonrpc": "2.0", "id": 1, "result": result}).encode())


def check(name, got, want):
    global total, good
    total += 1
    good += got == want
    print("ok   " + name if got == want else "FAIL %s: got %r want %r" % (name, got, want))


def put(path, text, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", newline="") as stream:
        stream.write(text)
    os.chmod(path, mode)


def get(path):
    try:
        with open(path, newline="") as stream:
            return stream.read()
    except FileNotFoundError:
        return None


server = ThreadingHTTPServer(("127.0.0.1", 0), Daemon)
threading.Thread(target=server.serve_forever, daemon=True).start()
HOME, MEM, PROJ, OTHER, BIN = (T + name for name in ("/home", "/mem", "/proj", "/other", "/bin"))
VALUE = uuid.uuid4().hex   # made up; only the fake daemon sees it
settings = "".join("%s=%s\n" % pair for pair in (
    ("DRSG_TOKEN", VALUE), ("DRSG_API", "http://127.0.0.1:%d/rpc" % server.server_port), ("DRSG_PLANE", "memory")))
for path in (PROJ + "/.drsg", OTHER + "/.drsg", MEM):
    put(path + "/env", settings)
os.makedirs(PROJ + "/sub")
HOOKS, SERVERS, LIST = HOME + "/.gemini/config/hooks.json", HOME + "/.gemini/config/mcp_config.json", MEM + "/antigravity.json"
SKILL = HOME + "/.agents/skills/codegraph"
os.makedirs(HOME + "/.claude/skills/codegraph")
os.makedirs(BIN)
os.symlink(sys.executable, BIN + "/python3")
os.symlink(shutil.which("git"), BIN + "/git")
ENV = {"PATH": BIN, "HOME": HOME, "DRSG_MEM_DIR": MEM, "PYTHONDONTWRITEBYTECODE": "1", "DRSG_EVENT_LANES": "outer-lane",
       "CLAUDE_PROJECT_DIR": "/outer", "EVENT_POLL_OWNER_PID": str(os.getpid()), "AGY_USERNS_FILE": T + "/userns"}
AGAIN = "run setup.sh --project %s --antigravity" % PROJ


def script(name, *args):
    done = subprocess.run([sys.executable, TOOLS + "/" + name] + list(args), text=True, capture_output=True, env=ENV)
    return done.returncode, (done.stdout + done.stderr).strip()


def config(*args):
    return script("agy_config.py", *args)


def pretty(value):
    return json.dumps(value, indent=2, ensure_ascii=False) + "\n"


# C: configuration
ERROR = "ERROR: nothing was set up for Antigravity: "
check("C1 agy is not there", [config("on", PROJ), get(HOOKS), get(SERVERS), get(LIST), os.path.lexists(SKILL)],
      [(1, ERROR + "agy is not installed; see https://antigravity.google/docs/cli/install"), None, None, None, False])
put(BIN + "/agy", "#!/bin/sh\necho 1.6.7\n", 0o755)
check("C1 no memory layer", config("on", T + "/none"), (1, ERROR + T + "/none has no memory layer yet; run setup.sh --project first"))
RULES, MD = HOME + "/.gemini/AGENTS.md", PROJ + "/AGENTS.md"
LONG = [HOME + "/.gemini/drsg/%s.md" % name for name in ("AGENT-EFFICIENCY-TESTING", "AGENT-EFFICIENCY-OPERATIONS", "CROSS-PROJECT-EXECUTION", "CROSS-PROJECT-COMMIT")]
RC = HOME + "/.bashrc"
WRITTEN = ["updated " + path for path in [HOOKS, SERVERS, RULES] + LONG] + ["updated %s (takes effect in a new shell)" % RC]
SHELL = '[ -f "%s/agy-shell.sh" ] && . "%s/agy-shell.sh"\n' % (TOOLS, TOOLS)
put(RC, "alias x=y\n")
MADE = "created %s; git does not ignore it" % MD
check("C2 on", config("on", PROJ), (0, "\n   ".join(WRITTEN + [MADE])))
COMMAND = "python3 %s/agy-hook.py" % TOOLS
MINE = {"drsg-harness-kit": {"SessionStart": [{"type": "command", "command": COMMAND, "timeout": 15}],
                             "PreInvocation": [{"type": "command", "command": COMMAND, "timeout": 25}],
                             "Stop": [{"type": "command", "command": COMMAND, "timeout": 15}],
                             "PreToolUse": [{"matcher": "*", "hooks": [{"type": "command", "command": COMMAND, "timeout": 20}]}]}}
KIT = {"drsg": {"command": "python3", "args": [TOOLS + "/agy-mcp.py", "memory"]},
       "drsg-events": {"command": "python3", "args": [TOOLS + "/agy-mcp.py", "events"]},
       "codegraph": {"command": "python3", "args": [TOOLS + "/codegraph-router.py"]}}
check("C2 the whole files", [get(HOOKS), get(SERVERS)], [pretty(MINE), pretty({"mcpServers": KIT})])
check("C2 the skills agy reads", os.path.islink(SKILL), True)
check("C2 on again, refresh, check", [config("on", PROJ), config("refresh"), config("uses", PROJ)[0], config("uses", OTHER)[0], config("check")],
      [(0, ""), (0, ""), 0, 1, (0, "ok   Antigravity configuration in place for 1 project(s)")])
check("S1 the line in ~/.bashrc, once", get(RC), "alias x=y\n" + SHELL)
put(RC, "alias x=y\n#" + SHELL)
check("S1 commented out by the user: it stays so", [config("refresh"), config("check")[0], get(RC)], [(0, ""), 0, "alias x=y\n#" + SHELL])
put(RC, "alias x=y\n")
check("S1 gone: the audit says so, refresh writes it", [config("check"), config("refresh"), get(RC)],
      [(1, "FAIL %s: kit settings missing or outdated; %s" % (RC, AGAIN)), (0, WRITTEN[-1]), "alias x=y\n" + SHELL])
put(T + "/userns", "1\n")
BLOCKED = "note: this system blocks the sandbox of agy, so its auto mode is off; README.md, Antigravity, has the AppArmor profile"
known = os.path.exists("/etc/apparmor.d/agy")   # on this machine; then there is nothing to say
check("S2 Linux blocks the sandbox: a note", [config("check"), config("on", PROJ)],
      [(0, "ok   " + ("Antigravity configuration in place for 1 project(s)" if known else BLOCKED)), (0, "" if known else BLOCKED)])
put(T + "/userns", "0\n")
check("S2 it does not: none", config("check"), (0, "ok   Antigravity configuration in place for 1 project(s)"))
text, BLOCKS = get(RULES) or "", get(MD) or ""
check("R1 the shared rules, between markers", [text.splitlines()[:1] + text.splitlines()[-1:], re.findall(r"^#+ .*", text, re.M)[:3], "跨项目审核与授权" in text],
      [["<!-- drsg-harness-kit:antigravity:begin -->", "<!-- drsg-harness-kit:antigravity:end -->"],
       ["## drsg-harness-kit in Antigravity", "# 主分支工作流", "## 在主工作区、当前检出的分支上工作"], True])
OURS = "Rule files of other tools, such as `CLAUDE.md`, are not yours"
check("R1 nothing meant for another agent", [line for path in [RULES] + LONG for line in (get(path) or "-").splitlines()
      if re.search(r"[Cc]odex|dsh|~/\.claude|CLAUDE|/new|apply_patch", line) and OURS not in line], [])
check("R1 files it names are there", sorted(set(re.findall(r"~/\.gemini/drsg/[\w-]+\.md", text))), sorted(path.replace(HOME, "~") for path in LONG if os.path.isfile(path)))
check("R1 agy reads all of it", len(text.encode()) < 24000, True)
check("R2 the project's blocks", re.findall(r"^## .*", BLOCKS, re.M)[:1], ["## Cross-project Events"])
put(RULES, "mine\r\n" + text.replace("主分支", "x"))
put(LONG[0], "old\n")
put(MD, BLOCKS.replace("an `Event`, not a `Fact`", "OLD"))
check("R3 the audit sees old rules", config("check"), (1, "\n".join(
    ["FAIL %s: kit rules missing or outdated; %s" % (path, AGAIN) for path in (RULES, LONG[0])]
    + ["FAIL %s: kit rules missing or outdated; run setup.sh --project %s" % (MD, PROJ)])))
config("refresh")
check("R3 refresh repairs them, the user's text stays", [get(RULES), get(MD), get(LONG[0]) != "old\n"], ["mine\r\n\n" + text, BLOCKS, True])
put(PROJ + "/GEMINI.md", "ü" * 12001)
check("R3 a file agy cuts off is a note", config("check"), (0, "ok   note: %s/GEMINI.md has 24002 bytes; agy reads the first 24000" % PROJ))
os.unlink(PROJ + "/GEMINI.md")
put(RULES, text)
put(HOOKS, pretty(MINE).replace("agy-hook", "old-hook"))
check("C3 the audit sees an old hook", config("check"), (1, "FAIL %s: kit settings missing or outdated; %s" % (HOOKS, AGAIN)))
config("refresh")
check("C3 refresh repairs it", get(HOOKS), pretty(MINE))
put(BIN + "/agy", "#!/bin/sh\necho agy version 1.7.0\n", 0o755)
NOTE = "note: the kit was tested with agy 1.6.7, this is 1.7.0"
check("C3 another version is only a note", [config("check"), config("on", PROJ)], [(0, "ok   " + NOTE), (0, NOTE)])
put(BIN + "/agy", "#!/bin/sh\necho 1.6.7\n", 0o755)
config("on", OTHER)
config("off", PROJ)
check("C4 off, another project left", [get(HOOKS), config("uses", PROJ)[0], config("uses", OTHER)[0], get(MD)], [pretty(MINE), 1, 0, None])
put(MEM + "/codex.json", json.dumps({"projects": [PROJ]}))
config("off", OTHER)
check("C4 off, the last one; Codex keeps its skills", [get(HOOKS), get(SERVERS), get(LIST), os.path.islink(SKILL), config("check")],
      [None, None, None, True, (0, "")])
check("R4 no rules are left, nor the line in ~/.bashrc", [get(RULES), os.path.exists(HOME + "/.gemini/drsg"), get(RC)], [None, False, "alias x=y\n"])
os.unlink(MEM + "/codex.json")
config("on", PROJ)
put(MEM + "/dsh.json", json.dumps({"projects": [PROJ]}))
script("dsh_config.py", "off", PROJ)
check("C4 dsh goes, Antigravity keeps the skills and the project's blocks", [os.path.islink(SKILL), get(MD)], [True, BLOCKS])
put(MEM + "/codex.json", json.dumps({"projects": [PROJ]}))
script("codex_config.py", "off", PROJ)
check("C4 so when Codex goes", [os.path.islink(SKILL), get(MD)], [True, BLOCKS])
put(MEM + "/dsh.json", json.dumps({"projects": [PROJ]}))
config("off", PROJ)
check("C4 and the other way round", [os.path.islink(SKILL), get(MD)], [True, BLOCKS])
os.unlink(MEM + "/dsh.json")
config("on", PROJ)
config("off", PROJ)
check("C4 the last agent takes them away", [os.path.lexists(SKILL), get(MD)], [False, None])
OWN = '{"mine": {"Stop": []},\n "n": "ü"}'
YOURS = '{"theme": 1, "mcpServers": {"drsg": {"url": "mine"}, "x": {"command": "x"}}}'
put(HOOKS, OWN, 0o600)
put(SERVERS, YOURS)
check("C5 the user's part stays", [config("on", PROJ), json.loads(get(HOOKS)), json.loads(get(SERVERS)), oct(os.stat(HOOKS).st_mode & 0o777), config("check")],
      [(0, "\n   ".join(WRITTEN + ["kept your own MCP server drsg; the kit's was not written", MADE])),
       dict(json.loads(OWN), **MINE), {"theme": 1, "mcpServers": {"drsg": {"url": "mine"}, "x": {"command": "x"}, "drsg-events": KIT["drsg-events"], "codegraph": KIT["codegraph"]}},
       "0o600", (0, "ok   note: %s has your own MCP server drsg; the kit's is not used" % SERVERS)])
config("off", PROJ)
check("C5 off leaves only that", [json.loads(get(HOOKS)), json.loads(get(SERVERS))], [json.loads(OWN), json.loads(YOURS)])
put(HOOKS, "")
put(SERVERS, '{"mcpServers": {}}')
config("off", PROJ)
check("C5 off with nothing of ours changes nothing", [get(HOOKS), get(SERVERS)], ["", '{"mcpServers": {}}'])
for name, path, text in (("comments", HOOKS, "// x\n{}"), ("a list", HOOKS, "[]"), ("odd servers", SERVERS, '{"mcpServers": []}')):
    put(HOOKS, "{}")
    put(SERVERS, "{}")
    put(path, text)
    check("C6 %s: nothing is written" % name, [config("on", PROJ), get(path), get(LIST)],
          [(1, "ERROR: nothing was written for Antigravity: %s is not plain JSON of the usual shape" % path), text, None])
os.unlink(HOOKS)
os.unlink(SERVERS)
config("on", PROJ)
check("C7 the token is in no file of agy", subprocess.run(["grep", "-rlF", VALUE, HOME], text=True, capture_output=True).stdout, "")


# H: the hook, run by processes named agy
LOOP = """import json, subprocess, sys
for line in sys.stdin:
    done = subprocess.run(json.loads(line)[0], input=json.loads(line)[1], text=True, capture_output=True)
    print(json.dumps(done.stdout), flush=True)"""


class Agy:
    """One agy process. `flags` are its arguments."""

    def __init__(self, *flags):
        self.child = subprocess.Popen(["agy", "-c", LOOP] + list(flags), executable=sys.executable, text=True,
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=ENV, cwd=T)

    def raw(self, text):
        self.child.stdin.write(json.dumps([[sys.executable, TOOLS + "/agy-hook.py"], text]) + "\n")
        self.child.stdin.flush()
        return json.loads(json.loads(self.child.stdout.readline()) or "null")

    def hook(self, event, cwd=PROJ, session="s-1", prompt="", root=None):
        """The texts it adds for the model."""
        got = self.raw(json.dumps({"hookEventName": event, "conversationId": session, "rootConversationId": root or session,
                                   "cwd": cwd, "transcriptPath": T + "/%s.jsonl" % session, "lastUserInput": prompt}))
        return [step["systemMessage"]["systemMessage"] for step in got.get("injectSteps", [])] if got else []

    def end(self):
        self.child.stdin.close()
        self.child.wait()


def record(kind, session="s-1", end="\n", **more):
    with open(T + "/%s.jsonl" % session, "a") as stream:
        stream.write(json.dumps(dict({"type": kind, "content": "x"}, **more)) + end)


def brief(texts):
    return ["memory" if text.startswith("# dr-strange memory (proj)\n") else "recall" if text == RECALL else text for text in texts]


def logged():
    text = get(MEM + "/logs/antigravity.log") or ""
    if text:
        os.unlink(MEM + "/logs/antigravity.log")
    return [re.sub(r"^\S+Z ", "", line) for line in text.splitlines()]


PROMPT = "zebra deployment gotcha"   # in s-1 not one of the 15% user_prompt.py keeps silent on purpose
RULED = "Rules of this project, in addition to its AGENTS.md:\n\n"
RECALL = "# Relevant memory\n- (fact-1) zebra deployment gotcha"
ONLY = ("本会话是 Antigravity 会话，对 Event 只读：可以看，可以用 event_post / event_reply 发送和回复；"
        "除非用户明确要求，不要执行这些 Event，也不能关闭它们。"
        "要接 Event，请用户改用 agy --no-server 启动（恢复会话用 agy --no-server -c）。")
TELL = "用户还没看到下面这段，请在这次回答的开头用一两句话转告："
LISTED = "- [handoff from sender] SUMMARY-1  <evt-1>"
one = Agy()
first = one.hook("SessionStart", cwd=PROJ + "/sub")
lines = "".join(first).splitlines()
check("H1 a session in a subdirectory gets the project's memory", [len(first), lines[:2]], [1, ["# dr-strange memory (proj)", ONLY]])
check("H1 Events are listed read-only", [line for line in lines if "Open for" in line][:1], ["⏳ Open for this project (read-only in a Google Antigravity session):"])
check("H1 and the model tells the user", lines[lines.index(TELL):][:4] if TELL in lines else lines, [TELL, "⏳ drsg memory — open for this project:", ONLY, LISTED])
check("H1 seen_at is not written", [query for query in asked if "seen_at" in query and "SET" in query], [])
record("USER_INPUT")
check("H2 a prompt recalls", one.hook("PreInvocation", prompt=PROMPT), [RECALL])
del asked[:]
record("PLANNER_RESPONSE", tool_calls=["USER_INPUT", "CHECKPOINT"])
begin = time.time()
check("H2 once; the next call of the model gets nothing and asks nothing", [one.hook("PreInvocation", prompt=PROMPT), asked], [[], []])
check("H2 and is quick", time.time() - begin < 0.5, True)
record("SYSTEM_MESSAGE")
check("H2 a wake-up is no prompt", one.hook("PreInvocation", prompt=PROMPT), [])
record("USER_INPUT", end="")
check("H2 a line still being written waits", one.hook("PreInvocation", prompt=PROMPT), [])
with open(T + "/s-1.jsonl", "a") as stream:
    stream.write("\n")
check("H2 and counts when it is complete", one.hook("PreInvocation", prompt=PROMPT), [RECALL])
record("CHECKPOINT")
again = "".join(one.hook("PreInvocation", prompt=PROMPT))
check("H3 after a compaction the memory is there again, and nothing to pass on", [again.count("# dr-strange memory (proj)"), TELL in again, LISTED in again], [1, False, True])
check("H3 once", one.hook("PreInvocation", prompt=PROMPT), [])
record("USER_INPUT")
del asked[:]
OPENED = one.hook("PreInvocation", prompt="kit-opening")
check("H3 the opening line of agy_launch.py is no prompt: what it is for", [len(OPENED), "".join(OPENED)[:30], asked], [1, "这一轮由 kit 的开场消息开始，不是用户输入。启动等待命令", []])
record("USER_INPUT")
check("H3 a command is no prompt", [one.hook("PreInvocation", prompt="/compact"), asked], [[], []])
two = Agy()
record("USER_INPUT")
check("H4 resumed in another process: the memory again, then the recall", brief(two.hook("PreInvocation", prompt=PROMPT)), ["memory", "recall"])
check("H4 once", two.hook("PreInvocation", prompt=PROMPT), [])
two.end()
once = Agy("-p", "x")
check("H5 a one-shot run is not asked to tell", [TELL in text for text in once.hook("SessionStart", session="s-2")], [False])
once.end()
del asked[:]
record("USER_INPUT", "s-3")
put(PROJ + "/CLAUDE.md", "@AGENTS.md\n")
record("CHECKPOINT")
got = one.hook("SessionStart", session="s-7") + one.hook("PreInvocation", prompt=PROMPT)
check("R5 where CLAUDE.md imports AGENTS.md the session gets the blocks, again when it was compacted and resumed",
      [[text == RULED + BLOCKS.strip() for text in got], ["# dr-strange memory" in text for text in got]],
      [[True, False, True, False], [False, True, False, True]])
three = Agy()
record("CHECKPOINT")
check("R5 also in the process it compacted in", [text.startswith(RULED) for text in one.hook("PreInvocation", prompt=PROMPT)], [True, False])
check("R5 not when it is only resumed", [text[:19] for text in three.hook("PreInvocation", prompt=PROMPT)], ["# dr-strange memory"])
three.end()
one.hook("PreInvocation", prompt=PROMPT)
os.unlink(PROJ + "/CLAUDE.md")
del asked[:]
check("H6 an unlisted project and a sub-agent get nothing",
      [one.hook(event, session="s-3", prompt=PROMPT, **more) for event in ("SessionStart", "PreInvocation")
       for more in ({"cwd": OTHER}, {"cwd": ""}, {"root": "s-1"})] + [asked, get(MEM + "/antigravity/s-3.json")], [[]] * 6 + [[], None])
put(MEM + "/antigravity/old.json", "{}")
os.utime(MEM + "/antigravity/old.json", (1, 1))
one.hook("SessionStart", session="s-4")
state = {"__name__": "agy_hook", "__file__": TOOLS + "/agy-hook.py"}
sys.path.insert(0, TOOLS)
os.environ["DRSG_MEM_DIR"] = MEM
exec(compile(get(TOOLS + "/agy-hook.py"), "agy-hook.py", "exec"), state)
put(MEM + "/antigravity/old.json", "{}")
os.utime(MEM + "/antigravity/old.json", (1, 1))
gone, unlink = [], os.unlink


def twice(path):
    gone.append(path)
    unlink(path)
    unlink(path)


state["os"].unlink = twice
try:
    state["State"]("s-8").save()
except OSError as error:
    gone = repr(error)
os.unlink = unlink
check("H7 two sessions clean up at once", [gone, os.path.exists(MEM + "/antigravity/s-8.json")], [[MEM + "/antigravity/old.json"], True])
check("H7 files of old sessions go", sorted(name for name in os.listdir(MEM + "/antigravity") if not name.endswith(".ended")), ["s-1.json", "s-2.json", "s-4.json", "s-7.json", "s-8.json"])
check("H8 nothing was logged so far", logged(), [])
check("H8 what is not understood is logged by its kind only", [one.raw("not json"), one.raw('{"hookEventName": "Stop"}'), one.hook("SessionStart", session="../x"), logged()],
      [{}, {}, [], ["?: JSONDecodeError", "Stop: KeyError", "SessionStart: ValueError"]])
os.rename(PROJ + "/.drsg/env", PROJ + "/.drsg/env.off")
check("H8 a project without its env file still gets an answer", isinstance(one.raw(json.dumps({"hookEventName": "SessionStart", "conversationId": "s-5", "cwd": PROJ})), dict), True)
os.rename(PROJ + "/.drsg/env.off", PROJ + "/.drsg/env")

# G: the guards, the question before a commit, and the consent for tools that only read
REVIEWER = T + "/reviewer"
ARCHIVE = REVIEWER + "/reviews/proj/docs/superpowers"
os.makedirs(ARCHIVE)
put(MEM + "/commit-auth.json", json.dumps({"reviewer": REVIEWER}))


def tool(name, cwd=PROJ, root=None, **args):
    """The answer to a tool call; a refusal by the name of its category."""
    got = one.raw(json.dumps({"hookEventName": "PreToolUse", "conversationId": "s-1", "rootConversationId": root or "s-1", "cwd": cwd,
                              "transcriptPath": T + "/s-1.jsonl", "toolCall": {"id": "1", "name": name, "args": args}}))
    if got.get("decision") != "deny":
        return got
    kind = re.search(r"\(category: ([\w-]+)", got["reason"])
    return kind[1] if kind else "reviewer" if "reviewer repository" in got["reason"] else got["reason"].splitlines()[0]


def run(command, **more):
    return tool("run_command", CommandLine=command, WaitMsBeforeAsync=500, **more)


def mcp(server, name, **more):
    return tool("call_mcp_tool", ServerName=server, ToolName=name, Arguments={}, **more)


def ask(text):
    return {"decision": "force_ask", "reason": text}


SECRET = HOME + "/.claude.json"
COMMIT = ask("这条命令会提交，是你要求的吗？ The command will commit. Did you ask for this?")
check("G1 ordinary calls are left to agy", [run("ls; git status; git log --grep commit; echo git commit; gh pr view 1"), tool("read_file", Path="a.txt"),
                                            tool("write_file", Path=PROJ + "/a.txt", Content="x"), tool("invoke_subagent", Prompt="git commit"), tool("update_steps")], [{}] * 5)
check("G2 credential files, by any tool name, in a sub-agent and in any directory",
      [run("cat " + SECRET), tool("read_file", Path=SECRET), tool("view_file", Path=SECRET), run("cat " + SECRET, root="s-0"),
       run("cat " + SECRET, cwd=OTHER), tool("read_file", Path=SECRET, cwd="")], ["claude-config"] * 6)
check("G2 agy's own", [tool("read_file", Path=HOME + "/.gemini/" + name) for name in ("config/mcp_config.json", "oauth_creds.json", "antigravity-cli/antigravity-oauth-token-unified")],
      ["mcp-config", "antigravity-login", "antigravity-login"])
BAD, FINE = REVIEWER + "/reviews/x/a.md", ARCHIVE + "/a.md"
check("G3 the reviewer's repository", [tool("write_file", Path=BAD, Content="x"), tool("edit_file", Path="../reviewer/reviews/x/a.md", Target="a", Replacement="b"),
                                       tool("edit_file", Path=BAD, Edits=[]), run("touch " + BAD), tool("write_file", Path=FINE, Content="x"), tool("read_file", Path=BAD)],
      ["reviewer"] * 4 + [{}] * 2)
check("G3 not from an unlisted project", tool("write_file", Path=BAD, Content="x", cwd=OTHER), {})
check("G4 a commit in any spelling and directory", [run(command) for command in ("git commit -m x", "git -C /a -c b=c commit -m x", "bash -c 'git commit -m x'", "git commit -m 'x")]
      + [run("git commit -m x", cwd=OTHER), run("git commit -m x", root="s-0")], [COMMIT] * 6)
check("G4 push, pull request", [run("git push"), run("gh pr create --fill")],
      [ask("这条命令会推送，是你要求的吗？ The command will push. Did you ask for this?"), ask("这条命令会开 PR，是你要求的吗？ The command will open a pull request. Did you ask for this?")])
check("G4 a refusal comes before the question", run("cat %s && git commit -m x" % SECRET), "claude-config")
YES, GRAPH = {"decision": "auto_approve"}, ask("这条查询可以改动代码图，要运行吗？ This query can change the code graph. Run it?")
check("G5 tools that only read run without a click", [mcp("codegraph", "graph_context"), mcp("codegraph", "graph_grep"), mcp("drsg", "list_planes")], [YES] * 3)
check("G5 nor do the Event tools", [mcp("drsg-events", "event_list"), mcp("drsg-events", "event_post"), mcp("drsg-events", "x")], [YES, YES, {}])
check("G5 the others do not", [mcp("codegraph", "graph_cypher"), mcp("drsg", "write_nodes"), mcp("drsg", "cypher"), mcp("drsg", "grep"), mcp("x", "list_planes")], [GRAPH] + [{}] * 4)
check("G5 nor in an unlisted project", [mcp("drsg", "list_planes", cwd=OTHER), mcp("codegraph", "graph_cypher", cwd=OTHER)], [{}, GRAPH])
written = get(SERVERS)
put(SERVERS, json.dumps({"mcpServers": {"drsg": {"command": "mine"}}}))
check("G5 nor for a server of the user's with our name", mcp("drsg", "list_planes"), {})
put(SERVERS, written)
check("G6 nothing was logged", logged(), [])
shutil.copytree(TOOLS, T + "/kit")
put(T + "/kit/sensitive-file-read-guard.py", "import time\ntime.sleep(20)\n")
HOOK = T + "/kit/agy-hook.py"
put(HOOK, get(HOOK).replace("root, AGENT), 8)", "root, AGENT), 1)"))
TOOLS, whole = T + "/kit", TOOLS
UNCHECKED = ask("kit 没能检查这条命令（见 ~/.drsg-memory/logs/antigravity.log），要运行吗？ The kit could not check this command. Run it?")
check("G6 a guard hangs: only git and gh are asked about", [run("git status"), run("ls"), tool("read_file", Path="a"), logged()], [UNCHECKED, {}, {}, ["PreToolUse: RuntimeError"] * 3])
put(T + "/kit/sensitive-file-read-guard.py", "raise SystemExit(1)\n")
check("G6 a guard breaks: the same", [run("git status"), run("ls"), logged()], [UNCHECKED, {}, ["PreToolUse: RuntimeError"] * 2])
TOOLS = whole

# M: the memory server
requests = [{"method": "initialize", "id": 1}, {"method": "notifications/initialized"}, {"method": "tools/list", "id": 2}, {"method": "plain", "id": 3},
            {"method": "refused", "id": 4}]


def memory():
    done = subprocess.run([sys.executable, TOOLS + "/agy-mcp.py", "memory"], input="\n".join(map(json.dumps, requests)) + "\n\n", text=True, capture_output=True, env=ENV)
    return [json.loads(line) for line in done.stdout.splitlines()], done.stderr


def failed(number, reason):
    return {"jsonrpc": "2.0", "id": number, "error": {"code": -32603, "message": "the memory daemon did not answer (%s)" % reason}}


del asked[:]
check("M1 answers, streamed or not", memory(), ([{"id": 1, "result": "ü"}, {"id": 2, "result": "ü"}, {"id": 3}, failed(4, "HTTP 401")], ""))
check("M1 with the token, and the daemon's session after the first", asked,
      [(request["method"], "Bearer " + VALUE, None if number == 0 else "m1") for number, request in enumerate(requests)])


# E: the Event tools. agy starts them; this one may not own Events, whatever the tests themselves run in
UNDER = ["agy", "-c", "import subprocess, sys; sys.exit(subprocess.run(sys.argv[1:]).returncode)"]


def events(*calls, cwd=PROJ + "/sub", root="s-1"):
    """What the calls (tool, arguments) of session s-1 get; without any, the names of the tools."""
    meta = {"antigravity.google/conversation_id": "s-1", "antigravity.google/root_conversation_id": root}
    lines = [{"jsonrpc": "2.0", "id": 0, "method": "tools/list", "params": {}}] + [
        {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": given, "_meta": meta}} for name, given in calls]
    done = subprocess.run(UNDER + [sys.executable, TOOLS + "/agy-mcp.py", "events"], executable=sys.executable,
                          input="".join(json.dumps(line) + "\n" for line in lines), text=True, capture_output=True, env=ENV, cwd=cwd)
    answers = [json.loads(line)["result"] for line in done.stdout.splitlines()]
    return [answer["content"][0]["text"] for answer in answers[1:]] if calls else sorted(tool["name"] for answer in answers for tool in answer["tools"])


REPLY = ("event_reply", {"event_key": "evt-0", "summary": "x"})
check("E1 the tools in a project, and nowhere else", [events(), events(cwd=OTHER)], [["event_fetch", "event_list", "event_post", "event_reply"], []])
listed = "".join(events(("event_list", {}), root="s-0"))
check("E2 a sub-agent may read", ["SUMMARY-1" in listed, listed.startswith("open ")], [True, True])
check("E2 and nothing else", [(re.findall(r'"action": "([^"]*)"', text) or [text])[0] for text in events(REPLY, ("event_post", {}), root="s-0")],
      ["%s is not available in a sub-agent; leave it to the agent that started you" % name for name in ("event_reply", "event_post")])
check("E2 the session itself may answer", ["sub-agent" in text for text in events(REPLY) + events(REPLY, root="")], [False, False])
check("E3 closing and committing are not offered", events(("event_done", {"key": "evt-1"}), ("commit_auth_apply", {"event_key": "evt-1"})),
      ["ValueError: %s is not available in this Antigravity session; it needs one started with agy --no-server" % name for name in ("event_done", "commit_auth_apply")])
# Started from a Claude Code session: that session is not the one that asks.
WHO = """import os, sys
sys.path[:0] = [%r, %r]
import drsg_hook_common, event
print(event._claude_process(), drsg_hook_common._claude_pid())""" % (TOOLS, TOOLS + "/templates/hooks")
INSIDE = "import subprocess, sys; subprocess.run([sys.argv[1], '-c', *sys.argv[2:]], executable='/proc/self/exe')"


def who(**more):
    env = {name: value for name, value in dict(ENV, **more).items() if name != "EVENT_POLL_OWNER_PID"}
    return subprocess.run(["claude", "-c", INSIDE, "agy", INSIDE, "python3", WHO], executable=sys.executable, text=True, capture_output=True, env=env).stdout.strip()


check("E4 no other session is taken for this one", [who(DRSG_HARNESS="antigravity"), who()], ["(0, None) None"] * 2)
server.shutdown()
server.server_close()
check("M2 the daemon is down", memory(), ([failed(number, "URLError") for number in (1, 2, 3, 4)], ""))
down = one.hook("SessionStart", session="s-6")
check("M2 the session starts, and is told", [len(down), "DrSG memory is unavailable" in "".join(down)], [1, True])
one.end()
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
