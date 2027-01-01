#!/usr/bin/env bash
# The kit in dsh: its configuration, dsh-hook.py, and dsh-plugin.mjs under node with a
# stand-in for dsh. A fake daemon answers the hooks. The last line is "PASS n/n".
set -u
unset CLAUDE_CONFIG_DIR CLAUDE_SKILLS_DIR CLAUDE_PROJECT_DIR CODEX_HOME DSH_HOME DRSG_MEM_DIR
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
command -v node >/dev/null || { echo "SKIPPED: node is not installed, nothing was tested"; exit 1; }
cat >"$T/drive.mjs" <<'JS'
// drive.mjs <plugin> <steps as JSON>: a stand-in for dsh; prints what the plugin did.
const [plugin, steps] = process.argv.slice(2)
const { apply } = await import(plugin)
// As in dsh headless: what a session of dsh web does with Events is in dsh-owner.sh.
const on = {}, out = [], services = { headlessStartup: true }, sessions = {}
apply({ on: (event, listener) => { on[event] = listener }, get: name => services[name], effect: () => {}, inject: () => {}, agents: { list: () => [], get: () => {} } })
const instructions = value => out.push(['instructions', on['internal/config']({ runtime: { name: 'agent-instructions' } }, () => value)])
if (!steps.includes('"instructions"')) { instructions({}); out.pop() }
for (const [what, header, value] of JSON.parse(steps)) {
  // What the model sees: a step's messages join it, compaction empties it.
  const seen = sessions[JSON.stringify(header)] ??= { events: [], header, surface: { nodes: [] }, eventAt: at => seen.events[at] }
  if (what === 'instructions') { instructions(header); continue }
  if (what === 'compact') { seen.surface.nodes = []; continue }
  const agent = { session: seen, inject: m => out.push(['inject', m.source.kind, m.role, m.content[0].text]) }
  if (what === 'created') out.push(['created', await on['agent/created']({ agent, source: value }) ?? null])
  if (what === 'throw') { agent.inject = () => { throw new Error('closed') }; await on['agent/created']({ agent, source: value }) }
  if (what === 'step') {
    const messages = value.map(([kind, text]) => ({ role: 'user', source: { kind }, content: [{ type: 'text', text }] }))
    const got = await on['agent/pre-step']({ agent, messages }, async () => ({ kind: 'enter', messages }))
    for (const m of got.messages) seen.surface.nodes.push(seen.events.push({ data: m }) - 1)
    out.push(['step', got.messages.slice(value.length).map(m => [m.source.kind, m.content[0].text])])
  }
  if (what === 'tool') {
    const { name, args, mode, headless, rest = { kind: 'allow' } } = value
    services.permissionPresets = mode && { current: () => mode }
    services.headlessStartup = headless
    out.push(await on['tools/pre-execute']({ agent, name, arguments: args }, async () => rest))
  }
  if (what === 'config') out.push(['config', on['internal/config']({ entry: { id: header } }, () => value)])
}
console.log(JSON.stringify(out))
JS
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import json, os, re, shutil, subprocess, sys, threading, uuid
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
        if query == "MATCH (p:Project) RETURN p":
            result["nodes"] = [{"properties": {"path": PROJ}}]
        if "f.summary, f.created_at" in query:
            result["rows"] = [[PROJ, "fact-1", "zebra deployment gotcha", 1, None]]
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
PATCH, LIST, SKILL = HOME + "/.dsh/cordis.patch.yml", MEM + "/dsh.json", HOME + "/.agents/skills/codegraph"
os.makedirs(HOME + "/.claude/skills/codegraph")
ENV = {"PATH": BIN + ":/usr/bin:/bin", "HOME": HOME, "DRSG_MEM_DIR": MEM, "PYTHONDONTWRITEBYTECODE": "1",
       "DRSG_EVENT_LANES": "outer-lane", "CLAUDE_PROJECT_DIR": "/outer", "EVENT_POLL_OWNER_PID": str(os.getpid())}
AGAIN = "run setup.sh --project %s --dsh" % PROJ


def fake(name, version):
    put(BIN + "/" + name, "#!/bin/sh\necho %s\n" % version, 0o755)


def config(*args, env=ENV):
    done = subprocess.run([sys.executable, TOOLS + "/dsh_config.py"] + list(args), text=True, capture_output=True, env=env)
    return done.returncode, (done.stdout + done.stderr).strip()


# C: configuration. A directory with only python3 in it: the machine's own node must not be found.
os.makedirs(BIN)
os.symlink(sys.executable, BIN + "/python3")
os.symlink(shutil.which("git"), BIN + "/git")
ENV["PATH"] = BIN
NODE = "dsh needs Node 24.22.3 or later in 24, or 26.13.1 or later; `node` is "
ERROR = "ERROR: nothing was set up for dsh: "
check("C1 dsh is not there", config("on", PROJ), (1, ERROR + "dsh is not installed; install it with: npm install -g @deepseek-ai/dsh@0.3.0-rc.5"))
fake("dsh", "0.3.0-rc.5")
check("C1 node is not there", config("on", PROJ), (1, ERROR + NODE + "not there"))
for node in ("v24.16.0", "v24.22.2", "v25.9.0", "v26.13.0", "v22.99.0"):
    fake("node", node)
    check("C1 Node " + node, config("on", PROJ), (1, ERROR + NODE + node[1:]))
check("C1 nothing was written", [get(PATCH), get(LIST), os.path.lexists(SKILL), get(PROJ + "/AGENTS.md")], [None, None, False, None])
fake("node", "v26.13.1")
check("C1 no memory layer", config("on", T + "/none"), (1, ERROR + T + "/none has no memory layer yet; run setup.sh --project first"))
fake("node", "v24.22.3")
RULES, LONG = HOME + "/.dsh/AGENTS.md", [HOME + "/.dsh/drsg/AGENT-EFFICIENCY-%s.md" % name for name in ("TESTING", "OPERATIONS")] + [HOME + "/.dsh/drsg/CROSS-PROJECT-%s.md" % name for name in ("EXECUTION", "COMMIT")]
MD = PROJ + "/AGENTS.md"
check("C2 on", config("on", PROJ), (0, "\n   ".join(["updated " + path for path in [PATCH, RULES] + LONG] + ["created %s; git does not ignore it" % MD])))
URL = "http://127.0.0.1:%d/mcp" % server.server_port
BLOCK = """# drsg-harness-kit:begin (written by setup.sh --dsh; changes in here are overwritten)
- insert:
    - id: "drsg-kit"
      name: "%s/dsh-plugin.mjs"
    - id: "drsg-kit-lane-label"
      name: "%s/dsh-lane-label/index.js"
    - id: "drsg-kit-memory"
      name: "@deepseek-ai/dsh-mcp-client"
      config: {"serverName": "drsg", "transport": "streamable-http", "url": "%s"}
    - id: "drsg-kit-codegraph"
      name: "@deepseek-ai/dsh-mcp-client"
      config: {"serverName": "codegraph", "transport": "stdio", "command": "python3", "args": ["%s/codegraph-router.py"]}
# drsg-harness-kit:end
""" % (TOOLS, TOOLS, URL, TOOLS)
check("C2 the whole file", get(PATCH), BLOCK)
check("C2 the skills dsh reads", os.readlink(SKILL) if os.path.islink(SKILL) else None, HOME + "/.claude/skills/codegraph")
check("C2 on again, refresh, check", [config("on", PROJ), config("refresh"), config("uses", PROJ)[0], config("uses", OTHER)[0], config("check")],
      [(0, ""), (0, ""), 0, 1, (0, "ok   dsh configuration in place for 1 project(s)")])
text = get(RULES) or ""
check("R1 the shared rules, between markers", [text.splitlines()[:1] + text.splitlines()[-1:], re.findall(r"^#+ .*", text, re.M)[:3], "跨项目审核与授权" in text],
      [["<!-- drsg-harness-kit:dsh:begin -->", "<!-- drsg-harness-kit:dsh:end -->"], ["## drsg-harness-kit in dsh", "# 主分支工作流", "## 在主工作区、当前检出的分支上工作"], True])
OURS = "Rule files of other tools, such as `CLAUDE.md`, are not yours"
check("R1 nothing meant for another agent", [line for path in [RULES] + LONG for line in (get(path) or "-").splitlines()
      if re.search(r"[Cc]odex|~/\.claude|CLAUDE|/new", line) and OURS not in line], [])
check("R1 files it names are there", sorted(set(re.findall(r"~/\.dsh/drsg/[\w-]+\.md", text))), sorted(path.replace(HOME, "~") for path in LONG if os.path.isfile(path)))
BLOCKS = get(MD) or ""
check("R2 the project's blocks, for any agent", [re.findall(r"^## .*", BLOCKS, re.M)[:1], "--codex" in BLOCKS], [["## Cross-project Events"], False])
config("refresh")
put(MD, BLOCKS.replace("an `Event`, not a `Fact`", "OLD"))
put(LONG[0], "old\n")
put(RULES, "mine\r\n" + text.replace("主分支", "x"))
check("R3 the audit sees old rules", config("check"), (1, "\n".join(
    ["FAIL %s: kit rules missing or outdated; %s" % (path, AGAIN) for path in (RULES, LONG[0])]
    + ["FAIL %s: kit rules missing or outdated; run setup.sh --project %s" % (MD, PROJ)])))
config("refresh")
check("R3 refresh repairs them, the user's text stays", [get(RULES), get(MD), get(LONG[0]) != "old\n"], ["mine\r\n\n" + text, BLOCKS, True])
put(PATCH, BLOCK.replace("codegraph-router", "old"))
check("C3 the audit sees an old block", config("check"), (1, "FAIL %s: kit settings missing or outdated; %s" % (PATCH, AGAIN)))
config("refresh")
check("C3 refresh repairs it", get(PATCH), BLOCK)
fake("dsh", "0.4.0")
NOTE = "note: the kit was tested with dsh 0.3.0-rc.5, this is 0.4.0"
check("C3 another dsh version is only a note", [config("check"), config("on", PROJ)], [(0, "ok   " + NOTE), (0, NOTE)])
fake("node", "v24.16.0")
check("C3 the audit sees an old Node", config("check"), (1, "FAIL " + NODE + "24.16.0"))
fake("node", "v24.22.3")
fake("dsh", "0.3.0-rc.5")
config("on", OTHER)
config("off", PROJ)
check("C4 off, another project left", [get(PATCH), config("uses", PROJ)[0], config("uses", OTHER)[0]], [BLOCK, 1, 0])
put(MEM + "/codex.json", json.dumps({"projects": [PROJ]}))
config("off", OTHER)
check("C4 off, the last one; Codex keeps its skills", [get(PATCH), get(LIST), os.path.islink(SKILL), config("check")], [None, None, True, (0, "")])
check("R4 off: only the user's text is left", [get(RULES), os.path.exists(HOME + "/.dsh/drsg"), get(MD), get(OTHER + "/AGENTS.md")],
      ["mine\r\n", False, None, None])
put(RULES, "x\n<!-- drsg-harness-kit:dsh:begin -->\nmine\n")
check("R4 half a block: nothing is written", [config("on", PROJ), get(PATCH), get(LIST)],
      [(1, "ERROR: nothing was written for dsh: a kit marker in AGENTS.md is missing, repeated or out of order"), None, None])
os.unlink(RULES)


def codex(*args):
    return subprocess.run([sys.executable, TOOLS + "/codex_config.py"] + list(args), capture_output=True, env=ENV).returncode


config("on", PROJ)
codes, kept = [codex("on", PROJ)], []
for turn, name in ((config, "off"), (config, "on"), (codex, "off")):
    turn(name, PROJ)
    kept.append(get(MD))
config("off", PROJ)
check("R4 the project's blocks stay until dsh and Codex are both off", [codes, kept, get(MD)], [[0], [BLOCKS] * 3, None])
put(MEM + "/codex.json", json.dumps({"projects": [PROJ]}))
shutil.copytree(TOOLS, MEM + "/tools")
shutil.copytree(os.path.dirname(TOOLS) + "/claude", MEM + "/claude")
os.unlink(MEM + "/codex.json")
config("on", PROJ)
put(PROJ + "/CLAUDE.md", "")


def option(name):
    subprocess.run(["bash", TOOLS + "/install.sh", name, PROJ], capture_output=True, env=dict(ENV, PATH=os.environ["PATH"]))
    return "## Cross-project Events" in (get(MD) or "")


check("R5 the switches of install.sh, with dsh alone", [option("--no-compact-instructions"), option("--compact-instructions")], [False, True])
config("off", PROJ)
for path in (MEM + "/tools", MEM + "/claude"):
    shutil.rmtree(path)
for path in (PROJ + "/CLAUDE.md", MD):
    if os.path.exists(path):
        os.unlink(path)
put(MEM + "/codex.json", json.dumps({"projects": [PROJ]}))
os.unlink(MEM + "/codex.json")
MINE = "# mine\r\n- id: x\n  config: { a: 1 }\n\n- insert:\n    - id: y\n      name: z"
put(PATCH, MINE, 0o600)
config("on", PROJ)
check("C5 the user's part stays, after ours", [get(PATCH) == BLOCK + MINE, oct(os.stat(PATCH).st_mode & 0o777)], [True, "0o600"])
config("off", PROJ)
check("C5 off gives it back byte for byte", [get(PATCH) == MINE, os.path.lexists(SKILL)], [True, False])
OWN = "- insert:\n    - id: m\n      name: q\n      config: { serverName: 'drsg', transport: stdio }\n"
put(PATCH, OWN)
check("C6 the user's own server stays", [config("on", PROJ), (get(PATCH) or "").count("serverName"), config("check")],
      [(0, "\n   ".join(["updated " + path for path in [PATCH, RULES] + LONG] + ["kept your own MCP server drsg; the kit's was not written", "created %s; git does not ignore it" % MD])), 2,
       (0, "ok   note: %s has your own MCP server drsg; the kit's is not used" % PATCH)])
config("off", PROJ)
PLAIN = "it is not a plain list with its items at the start of a line"
for name, text in (("a flow list", "[]\n"), ("an indented list", "# x\n  - id: a\n"), ("a document mark", "---\n- id: a\n"), ("a mapping", "a: 1\n")):
    put(PATCH, text)
    check("C7 %s is left alone" % name, [config("on", PROJ), get(PATCH), get(LIST)], [(1, "ERROR: %s not changed: %s" % (PATCH, PLAIN)), text, None])
put(PATCH, BLOCK.split("# drsg-harness-kit:end")[0])
check("C7 so is half a block", config("on", PROJ), (1, "ERROR: %s not changed: a kit marker in it is missing, repeated or out of order" % PATCH))
os.unlink(PATCH)
config("on", PROJ)
if os.path.isdir(HOME + "/.dsh"):
    shutil.copytree(HOME + "/.dsh", T + "/elsewhere")
    put(PATCH, "")
config("refresh", env=dict(ENV, DSH_HOME=T + "/elsewhere"))
check("C8 DSH_HOME", config("check", env=dict(ENV, DSH_HOME=T + "/elsewhere")), (0, "ok   dsh configuration in place for 1 project(s)"))
put(LIST, json.dumps({"projects": [PROJ]}))


# P: the plugin
def drive(*steps, plugin=TOOLS + "/dsh-plugin.mjs", env=ENV):
    env = dict(env, PATH=os.environ["PATH"])
    done = subprocess.run(["node", T + "/drive.mjs", plugin, json.dumps(steps)], text=True, capture_output=True, env=env, timeout=60)
    return json.loads(done.stdout) if done.returncode == 0 else [["error", None, None, done.stderr[-300:]]]


def session(cwd, **more):
    return dict({"id": "s1", "cwd": cwd}, **more)


def logged():
    text = get(MEM + "/logs/dsh.log") or ""
    if text:
        os.unlink(MEM + "/logs/dsh.log")
    return [re.sub(r"^\S+Z ", "", line) for line in text.splitlines()]


ONLY = ("本会话不接 Event，只读：可以看，不能发送、回复和关闭；除非用户明确要求，不要执行这些 Event。"
        "要处理它们，请用户打开 dsh web（会话还没选车道的，输入 /lane 选一条）、Claude Code 或 Codex。")
got = drive(["created", session(PROJ + "/sub"), "startup"])
lines = (got[0] + [None] * 4)[3]
lines = lines.splitlines() if lines else []
check("P1 a session in a subdirectory gets the project's memory", [got[0][:3], lines[:2]],
      [["inject", "drsg-harness-kit", "user"], ["# dr-strange memory (proj)", ONLY]])
check("P1 Events are listed read-only", [line for line in lines if "Open for" in line or "SUMMARY-1" in line],
      ["⏳ Open for this project (read-only in a dsh session):", "- [handoff from sender] SUMMARY-1  <evt-1>"])
check("P1 the daemon was asked, and seen_at is not written", [bool(queries), [query for query in queries if "seen_at" in query and "SET" in query]], [True, []])
del queries[:]
check("P2 an unlisted project and a sub-agent get nothing",
      [drive(["created", session(OTHER), "startup"], ["step", session(OTHER), [["user", "zebra deployment"]]],
             ["created", session(PROJ, origin="subagent"), "startup"], ["step", session(PROJ, origin="subagent"), [["user", "zebra deployment"]]]), queries],
      [[["created", None], ["step", []], ["created", None], ["step", []]], []])
found = (drive(["step", session(PROJ), [["user", "zebra deployment"]]])[0][1] or [["", ""]])[0]
check("P3 a prompt recalls", found, ["drsg-harness-kit", "# Relevant memory\n- (fact-1) zebra deployment gotcha"])
del queries[:]
check("P3 what the kit or a tool added does not", [drive(["step", session(PROJ), [["drsg-harness-kit", "zebra"], ["tool", "zebra"]]]), queries], [[["step", []]], []])
check("P4 the token goes to our server only", drive(["config", "include:drsg-kit-memory", {"url": "u", "headers": {"a": "b"}}], ["config", "include:mine", {"serverName": "drsg"}],
            ["config", "include:drsg-kit-memory", None]),
      [["config", {"url": "u", "headers": {"a": "b", "Authorization": "Bearer " + VALUE}}], ["config", {"serverName": "drsg"}], ["config", None]])
check("P4 and into no file", subprocess.run(["grep", "-rlF", VALUE, HOME, MEM], text=True, capture_output=True).stdout.split(), [MEM + "/env"])
check("P5 nothing was logged so far", logged(), [])
check("P5 the session closed meanwhile", [drive(["throw", session(PROJ), "startup"]), logged()], [[], ["SessionStart: Error"]])
check("P5 its directory is gone", [drive(["created", session(T + "/gone"), "startup"]), logged()], [[["created", None]], ["SessionStart: ENOENT"]])


# G: the guards, and the question before a commit
ALLOW = {"kind": "allow"}
REVIEWER = T + "/reviewer"
ARCHIVE = REVIEWER + "/reviews/proj/docs/superpowers"
os.makedirs(ARCHIVE)
put(MEM + "/commit-auth.json", json.dumps({"reviewer": REVIEWER}))


def tool(name, where=PROJ, header={}, mode="ask", **more):
    args = more.pop("args")
    return ["tool", session(where, **header), dict(more, name=name, args=args, mode=mode)]


def bash(command, **more):
    return tool("bash", args={"command": command, "description": "d"}, **more)


def ask(en, zh):
    return {"kind": "ask", "reason": en, "displayReason": {"en": en, "zh": zh}}


def short(got):
    """A refusal by its first line, up to the name of the category."""
    if not isinstance(got, dict) or got["kind"] != "deny":
        return got
    kind = re.search(r"\(category: ([\w-]+)", got["reason"])
    return kind[1] if kind else "reviewer" if "reviewer repository" in got["reason"] else got["reason"].splitlines()[0]


check("G1 ordinary calls run", drive(
    bash("ls; git status; git log --grep commit; echo git commit; gh pr view 1"), tool("read", args={"file_path": "a.txt"}), tool("grep", args={"pattern": "x"}),
    tool("write", args={"file_path": PROJ + "/a.txt", "content": "x"}), tool("skill", args={"name": "x"})), [ALLOW] * 5)
SECRET = HOME + "/.claude.json"
check("G2 credential files", [short(got) for got in drive(
    bash("cat " + SECRET), tool("read", args={"file_path": SECRET}), tool("read_image", args={"file_path": SECRET}),
    tool("grep", args={"pattern": "x", "path": SECRET}), tool("grep", args={"pattern": "x", "include": ".env"}),
    tool("read", args={"file_path": SECRET}, header={"origin": "subagent"}), tool("read", args={"file_path": SECRET}, mode="danger-full-access"))],
      ["claude-config"] * 4 + ["env"] + ["claude-config"] * 2)
check("G2 event.py by hand", ["event.py" in str(short(got)) for got in drive(bash("python3 ~/.drsg-memory/tools/event.py list"))], [True])
BAD, FINE = REVIEWER + "/reviews/x/a.md", ARCHIVE + "/a.md"
PATCHED = "*** Begin Patch\n*** Add File: %s\n+hi\n*** End Patch"
check("G3 the reviewer's repository", [short(got) for got in drive(
    tool("write", args={"file_path": BAD, "content": "x"}), tool("edit", args={"file_path": "../reviewer/reviews/x/a.md"}),
    tool("apply_patch", args={"input": PATCHED % BAD}), bash("touch " + BAD),
    tool("write", args={"file_path": FINE, "content": "x"}), tool("apply_patch", args={"input": PATCHED % FINE}))], ["reviewer"] * 4 + [ALLOW] * 2)
check("G3 from a command directory", [short(got) for got in drive(
    tool("bash", args={"command": "touch a.md", "workdir": REVIEWER}), tool("bash", args={"command": "touch " + BAD, "workdir": "sub"}))], ["reviewer"] * 2)
COMMIT = ask("The command will commit. Did you ask for this?", "这条命令会提交，是你要求的吗？")
PUSH = ask("The command will push. Did you ask for this?", "这条命令会推送，是你要求的吗？")
check("G4 a commit in any spelling", drive(*[bash(command) for command in (
    "git commit -m x", "git -C /a -c b=c commit -m x", "X=1 /usr/bin/git commit", "bash -c 'git commit -m x'", "git commit -F - <<EOF\nm\nEOF", "git commit -m 'x")]), [COMMIT] * 6)
check("G4 push, pull request, both, graph_cypher", drive(bash("git push"), bash("gh pr create --fill"), bash("git commit -m x && git push"),
                                                        tool("mcp__codegraph__graph_cypher", args={"repo": "r", "query": "q"})),
      [PUSH, ask("The command will open a pull request. Did you ask for this?", "这条命令会开 PR，是你要求的吗？"),
       ask("The command will commit, push. Did you ask for this?", "这条命令会提交、推送，是你要求的吗？"),
       ask("This query can change the code graph. Run it?", "这条查询可以改动代码图，要运行吗？")])
SUB = {"origin": "subagent"}
NOBODY = "This call needs the user's consent, and %s. Leave things as they are and %s."
FROM_SUB = {"kind": "deny", "reason": NOBODY % ("dsh cannot ask from a sub-agent", "report it to the main session, which can make this call")}
FROM_HEADLESS = {"kind": "deny", "reason": NOBODY % ("nobody can be asked in dsh headless", "say so; the user can continue this session in dsh web")}
check("G5 the permission mode decides", drive(*[bash("git commit -m x", **more) for more in (
    dict(mode="danger-full-access"), dict(mode="auto"), dict(mode="custom"), dict(mode=None), dict(header=SUB), dict(header=SUB, mode="danger-full-access"),
    dict(header=SUB, mode="auto"), dict(headless=True), dict(headless=True, mode="danger-full-access"))]),
      [ALLOW, ALLOW, COMMIT, COMMIT, FROM_SUB, ALLOW, ALLOW, FROM_HEADLESS, ALLOW])
OTHERS = [{"kind": "deny", "reason": "no"}, {"kind": "ask", "reason": "theirs"}]
check("G5 another plugin's answer stays", drive(*[bash("git commit -m x", rest=rest) for rest in OTHERS]), OTHERS)
check("G5 a refusal comes before the question", short(drive(bash("cat %s && git commit -m x" % SECRET))[0]), "claude-config")
check("G6 an unlisted project, no directory", drive(bash("git commit -m x", where=OTHER), tool("read", args={"file_path": SECRET}, where=OTHER), bash("git commit -m x", where=None)), [ALLOW] * 3)
check("G6 nothing was logged", logged(), [])
# R: rules the plugin adds, and the files dsh reads
put(PROJ + "/CLAUDE.md", "@AGENTS.md\n")
hello, sub = [["tool", "hello"]], {"origin": "subagent"}
steps = drive(["step", session(PROJ), hello], ["step", session(PROJ), hello], ["compact", session(PROJ)], ["step", session(PROJ), []], ["step", session(PROJ), []],
              ["step", session(PROJ, **sub), hello], ["step", session(OTHER), hello])
check("R6 rules where CLAUDE.md imports AGENTS.md: once, again after compaction, for a sub-agent", [[kind for kind, _ in step[1]] for step in steps],
      [["drsg-harness-kit-rules"], [], ["drsg-harness-kit-rules"], [], ["drsg-harness-kit-rules"], []])
text = (steps[0][1] or [["", ""]])[0][1]
check("R6 the same blocks", text.replace("Rules of this project, in addition to its AGENTS.md:\n\n", "") [:len(BLOCKS) - 1] + "\n", BLOCKS)
os.unlink(PROJ + "/CLAUDE.md")
check("R7 dsh reads no CLAUDE file, other names stay", drive(["instructions", {"maxBytes": 1}], ["instructions", {"instructionFileCandidates": ["AGENTS.md", "CLAUDE.md", "TEAM.md"], "localInstructionFileCandidates": ["AGENTS.local.md", "CLAUDE.local.md"]}]),
      [["instructions", {"maxBytes": 1, "instructionFileCandidates": ["AGENTS.md"], "localInstructionFileCandidates": ["AGENTS.local.md"]}],
       ["instructions", {"instructionFileCandidates": ["AGENTS.md", "TEAM.md"], "localInstructionFileCandidates": ["AGENTS.local.md"]}]])
check("R7 nothing was logged", logged(), [])
drive(["step", session(PROJ), []], ["step", session(PROJ), []], ["instructions", {}])
check("R7 dsh changed and CLAUDE.md is still read: one line says so", logged(), ["Rules: CLAUDE.md is still read"])
KIT = T + "/kit"
shutil.copytree(TOOLS, KIT)
PLUGIN = KIT + "/dsh-plugin.mjs"
UNCHECKED = ask("The kit could not check this command (see ~/.drsg-memory/logs/dsh.log). Run it?", "kit 没能检查这条命令（见 ~/.drsg-memory/logs/dsh.log），要运行吗？")
put(KIT + "/sensitive-file-read-guard.py", "raise SystemExit(1)\n")
check("G7 one guard breaks: only git and gh are asked about", [drive(bash("git status"), bash("ls"), plugin=PLUGIN), logged()],
      [[UNCHECKED, ALLOW], ["PreToolUse: exit 1"] * 2])
put(KIT + "/dsh-hook.py", "print('not json')\n")
check("P5 an answer that is no JSON", [drive(["created", session(PROJ), "startup"], plugin=PLUGIN), logged()], [[["created", None]], ["SessionStart: unreadable answer"]])
put(KIT + "/dsh-hook.py", "raise SystemExit(3)\n")
check("P5 a hook that fails", [drive(["step", session(PROJ), [["user", "zebra"]]], plugin=PLUGIN), logged()], [[["step", []]], ["Rules: exit 3", "UserPromptSubmit: exit 3"]])
check("G7 the guards do not run: only git and gh are asked about", [drive(
    bash("git status"), bash("gh repo view"), bash("ls"), tool("read", args={"file_path": "a"}), bash("git push", mode="danger-full-access"), plugin=PLUGIN), logged()],
      [[UNCHECKED, UNCHECKED, ALLOW, ALLOW, ALLOW], ["PreToolUse: exit 3"] * 5])
found = drive(tool("mcp__robotgo-ego-script__ego_script_start", args={"source": "x"}), plugin=PLUGIN)
check("G8 the guards do not run: a script does not either", [found[0]["kind"], "没能核对这份脚本" in found[0].get("reason", ""), logged()], ["deny", True, ["PreToolUse: exit 3"]])
found = drive(tool("mcp__robotgo-ego-script__ego_script_start", args={"source": "x"}), tool("mcp__robotgo-ego-script__ego_script_status", args={}))
check("G8 a script nobody approved; the other tools of that server", [found[0]["kind"], found[1]], ["deny", ALLOW])
put(KIT + "/dsh-hook.py", "import time\ntime.sleep(20)\n")
put(PLUGIN, (get(PLUGIN) or "").replace("16000", "300"))
check("P5 a hook that hangs", [drive(["created", session(PROJ), "startup"], plugin=PLUGIN), logged()], [[["created", None]], ["SessionStart: timeout"]])
check("P5 no env file, no token", [drive(["config", "include:drsg-kit-memory", {"url": "u"}], env=dict(ENV, DRSG_MEM_DIR=T + "/nomem")),
                                   "token: ENOENT" in (get(T + "/nomem/logs/dsh.log") or "")], [[["config", {"url": "u"}]], True])
server.shutdown()
server.server_close()
down = drive(["created", session(PROJ), "startup"])
check("P6 the daemon is down: the session starts, and is told", [down[0][0], (down[0] + [""] * 4)[3].startswith("DrSG memory is unavailable"), down[-1]], ["inject", True, ["created", None]])
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
