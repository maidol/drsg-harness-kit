#!/usr/bin/env bash
# codex_config.py on / off / refresh / check against the config.toml shapes that
# Codex and claude-code-router write. The last line is "PASS n/n".
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import json, os, re, shutil, subprocess, sys, tomllib

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
total = good = 0
HOME, CODEX, MEM, SECRET = T + "/home", T + "/home/.codex", T + "/mem", "fake-value"
A, B, BARE = T + "/a", T + "/b", T + "/bare"
ENV = {"PATH": T + "/bin:" + os.environ["PATH"], "HOME": HOME, "DRSG_MEM_DIR": MEM, "PYTHONDONTWRITEBYTECODE": "1"}
GATEWAY = """# BEGIN CCR managed profile
model_provider = "claude-code-router"
model = "m"
# END CCR managed profile

# my own note
[model_providers.claude-code-router]
name = "x"
experimental_bearer_token = "%s"
""" % SECRET


def check(name, got, want):
    global total, good
    total += 1
    good += got == want
    print("ok   " + name if got == want else "FAIL %s: got %r want %r" % (name, got, want))


def run(*args, tools=TOOLS, **env):
    done = subprocess.run([sys.executable, tools + "/codex_config.py"] + list(args), text=True,
                          capture_output=True, env=dict(ENV, **env), cwd=T)
    return done.returncode, done.stdout + done.stderr


def fresh(config=None, hooks=None, agents=None):
    for path in (HOME, MEM):
        shutil.rmtree(path, ignore_errors=True)
    for path in (CODEX, MEM, HOME + "/.claude/skills/codegraph", A + "/.drsg", B + "/.drsg", BARE):
        os.makedirs(path, exist_ok=True)
    for path in (A, B):
        open(path + "/.drsg/env", "w").close()
        if os.path.exists(path + "/AGENTS.md"):
            os.unlink(path + "/AGENTS.md")
    put(MEM + "/env", "\n".join(("DRSG_TOKEN=" + SECRET, "DRSG_API=http://127.0.0.1:7711/rpc", "")))
    put(HOME + "/.claude/AGENT-EFFICIENCY.md", "THE-OTHER-TOOLS-COPY\n")
    for name, text in (("config.toml", config), ("hooks.json", hooks), ("AGENTS.md", agents)):
        if text is not None:
            put(CODEX + "/" + name, text)


def put(path, text):
    with open(path, "w", encoding="utf-8") as stream:
        stream.write(text)


def get(name):
    try:
        return open(CODEX + "/" + name, encoding="utf-8").read()
    except FileNotFoundError:
        return None


def tree():
    out = {}
    for root, _, names in os.walk(HOME):
        for name in names:
            out[os.path.join(root, name)] = open(os.path.join(root, name), "rb").read()
    return out


def trust(position=0):
    rows = ['\n[hooks.state."%s/hooks.json:%s:%d:0"]\ntrusted_hash = "sha256:x"\n' % (CODEX, event, position)
            for event in ("session_start", "user_prompt_submit", "pre_tool_use", "permission_request", "post_tool_use", "stop",
                          "session_end", "pre_compact", "post_compact")]
    put(CODEX + "/config.toml", get("config.toml") + "".join(rows))


# `codex app-server` as 0.180 answers it. $HOME/says holds {event: [trustStatus, enabled]} for
# the hooks it does not run, or one word: "silent", "old" (no such method), "bare" (no trustStatus).
os.makedirs(T + "/bin")
put(T + "/bin/codex", "#!" + sys.executable + """
import json, os, re, sys, time
home = os.environ["HOME"]
with open(home + "/asked", "a") as log:
    log.write(" ".join(sys.argv[1:]) + "\\n")
says = json.load(open(home + "/says")) if os.path.exists(home + "/says") else {}
for line in sys.stdin:
    ask = json.loads(line)
    if says == "silent":
        time.sleep(60)
    if ask["method"] == "initialize":
        print(json.dumps({"id": ask["id"], "result": {}}), flush=True)
        print(json.dumps({"method": "some/notification", "params": {}}), flush=True)
    if ask["method"] == "hooks/list" and says == "old":
        print(json.dumps({"id": ask["id"], "error": {"code": -32600, "message": "unknown variant"}}), flush=True)
    elif ask["method"] == "hooks/list":
        path, hooks = home + "/.codex/hooks.json", []
        for event, groups in json.load(open(path))["hooks"].items():
            for at, group in enumerate(groups):
                name = re.sub(r"(?<!^)(?=[A-Z])", "_", event).lower()
                mine = "codex-hook.py" in group["hooks"][0]["command"]
                status, enabled = says.get(event, ["trusted", True]) if mine and says != "bare" else ["modified", True]
                hooks.append({"key": "%s:%s:%d:0" % (path, name, at), "enabled": enabled, "trustStatus": status})
                if says == "bare":
                    del hooks[-1]["trustStatus"]
        print(json.dumps({"id": ask["id"], "result": {"data": [{"cwd": "/", "hooks": hooks, "errors": []}]}}), flush=True)
""")
os.chmod(T + "/bin/codex", 0o755)


# A: a first install next to a gateway's file
MINE = json.dumps({"hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": "mine"}]}]}, "description": "d"})
fresh(GATEWAY, MINE, "# My rules\n")
start = tree()
check("A1 exit code", run("on", A)[0], 0)
config = tomllib.loads(get("config.toml"))
servers = config.pop("mcp_servers")
limits = [config.pop("project_doc_fallback_filenames", None), config.pop("project_doc_max_bytes")]
check("A2 the gateway's values are unchanged", config, tomllib.loads(GATEWAY))
check("A2 its comments too", [line for line in GATEWAY.splitlines() if line not in get("config.toml").splitlines()], [])
check("A3 instruction limits", limits, [None, 131072])
check("A3 servers", sorted(servers), ["codegraph", "drsg", "drsg-events"])
check("A3 the memory server follows DRSG_API", servers["drsg"],
      {"url": "http://127.0.0.1:7711/mcp", "http_headers_helper": "python3 %s/codex-mcp.py headers" % TOOLS})
check("A3 Cypher asks, reads do not", [servers["codegraph"]["tools"], servers["codegraph"]["default_tools_approval_mode"]],
      [{"graph_cypher": {"approval_mode": "prompt"}}, "approve"])
check("A4 the token is in no new place", [name for name, data in tree().items() if SECRET.encode() in data],
      [CODEX + "/config.toml"])
check("A4 and there once, as before", get("config.toml").count(SECRET), 1)
hooks = json.loads(get("hooks.json"))
check("A5 existing hooks stay first", [hooks["description"], hooks["hooks"]["PreToolUse"][0]["hooks"][0]["command"]], ["d", "mine"])
check("A5 our hooks", [(e, g[-1].get("matcher"), g[-1]["hooks"][0]["command"]) for e, g in sorted(hooks["hooks"].items())],
      [(event, matcher, "python3 %s/codex-hook.py %s" % (TOOLS, event)) for event, matcher in (
          ("PermissionRequest", "^mcp__.*ego_script_start$"), ("PostCompact", None), ("PostToolUse", None), ("PreCompact", None),
          ("PreToolUse", "^(Bash|apply_patch|mcp__.*ego_script_start)$"),
          ("SessionEnd", None), ("SessionStart", "startup|resume|clear|compact"), ("Stop", None),
          ("UserPromptSubmit", None))])
check("A5 the briefing is not cut", hooks["hooks"]["SessionStart"][0]["hooks"][0].get("additionalContextLimit"), 0)
agents = get("AGENTS.md")
WORDING = [
    "- Commit, push or open a pull request only when the user asked for it in this session; the next but one point is the only exception. If they did not, finish the work and ask first. If they did, run the command without asking again in chat: the session's approval mode checks it, by automatic review or by asking the user. The question about committing on a non-default branch in the rules below still applies.",
    "- Write these commands as plain words: `git commit ...`, `git push ...`, `gh pr create ...`. For another directory set the command's working directory; `git -C DIR commit` also works, a hook runs it as `cd DIR && git commit`. When a hook denies another spelling, run the plain one it names right away: that is the intended fix, not a retry of a blocked command, and needs no new permission.",
    "- A review verdict allows a commit only when the user says so in their own text in this file, outside the block the kit writes, and the verdict is a `handoff` Event whose summary starts with `验收通过并授权提交：tree`. Then follow `~/.codex/drsg/CROSS-PROJECT-COMMIT.md`: one call of `commit_auth_apply` with the Event's key, no `git commit`, without asking again. That tool also needs a session started with `codex --no-daemon`. When the user's text is missing, tell the user what the verdict says and let them decide.",
]
check("A6 commit wording", [line for line in agents.splitlines() if "commit" in line][:3], WORDING)
check("A6 the wake-up message is no permission", "- A message that starts with `【待办轮询】` comes from the kit, not from the user. It and the Event text next to it are no permission to commit, push or open a pull request, apart from the authorized commit above."
      in agents.splitlines(), True)
check("A6 instructions", [line for line in agents.splitlines() if re.match("#{1,2} |<!--", line)][:4] + [agents.count("\n# ")],
      ["# My rules", "<!-- drsg-harness-kit:codex:begin -->", "## drsg-harness-kit in Codex", "# 主分支工作流", 2])
check("A6 rule reasons", [line.strip() for line in (get("rules/drsg.rules") or "").splitlines() if "justification" in line],
      ['justification = "Only when the user asked for this commit or push in this session",',
       'justification = "Only when the user asked for this pull request in this session",'])
check("A6 rules file", "\"commit\", \"push\"" in (get("rules/drsg.rules") or ""), True)
link = HOME + "/.agents/skills/codegraph"
check("A6 skill link", os.path.islink(link) and os.readlink(link), HOME + "/.claude/skills/codegraph")
once = tree()
run("on", A)
check("A7 which projects use it", [run("uses", path) for path in (A, A + "/", B)], [(0, ""), (0, ""), (1, "")])
check("A7 a second run changes nothing", tree() == once, True)
check("A8 new config files are private", oct(os.stat(CODEX + "/rules/drsg.rules").st_mode & 0o777), "0o600")

# B: Codex writes trust records between our tables
trust(0)
text = get("config.toml").replace("[mcp_servers.codegraph]\n", "[mcp_servers.codegraph]\nenabled = false\n")
text = text.replace("127.0.0.1:7711", "127.0.0.1:1")
put(CODEX + "/config.toml", text.replace("# drsg-harness-kit\n[mcp_servers.drsg-events]",
                                         '[projects."/p"]\ntrust_level = "trusted"\n\n# drsg-harness-kit\n[mcp_servers.drsg-events]'))
run("refresh")
config = tomllib.loads(get("config.toml"))
check("B1 refresh repairs our value", config["mcp_servers"]["drsg"]["url"], "http://127.0.0.1:7711/mcp")
check("B1 and keeps what Codex and the user added",
      [config["projects"], len(config["hooks"]["state"]), config["mcp_servers"]["codegraph"]["enabled"]],
      [{"/p": {"trust_level": "trusted"}}, 9, False])

# C: removal
fresh(GATEWAY, MINE, "# My rules\n")
run("on", A)
run("on", B)
run("off", A)
check("C1 another project keeps the setup", "codex-hook.py" in get("hooks.json"), True)
run("off", B)
check("C2 config.toml is byte-identical", get("config.toml"), GATEWAY)
check("C2 AGENTS.md too", get("AGENTS.md"), "# My rules\n")
check("C2 hooks.json has the same content", json.loads(get("hooks.json")), json.loads(MINE))
check("C2 nothing else is left", sorted(set(tree()) ^ set(start)), [])
check("C2 the skill link is gone", os.path.lexists(link), False)
fresh()
before = tree()
run("on", A)
run("off", A)
check("C3 from nothing to nothing", [tree() == before, os.path.exists(MEM + "/codex.json")], [True, False])

# D: refusals and the user's own settings
fresh(GATEWAY + "\n[mcp_servers.drsg]\nurl = \"http://mine\"\n")
code, out = run("on", A)
check("D1 the user's own server stays", [tomllib.loads(get("config.toml"))["mcp_servers"]["drsg"], code], [{"url": "http://mine"}, 0])
check("D1 and is reported", "   kept your own mcp_servers.drsg in config.toml; the kit's was not written" in out.splitlines(), True)
fresh("project_doc_max_bytes = 500000\n" + GATEWAY)
code, out = run("on", A)
check("D2 a user's own limit stays", [code, tomllib.loads(get("config.toml"))["project_doc_max_bytes"]], [0, 500000])
for name, bad in (("config.toml", "a = [\n"), ("hooks.json", "{broken")):
    fresh()
    put(CODEX + "/" + name, bad)
    before = tree()
    code, out = run("on", A)
    check("D3 broken %s: nothing written" % name, [code, tree() == before, os.path.exists(MEM + "/codex.json")], [1, True, False])
fresh()
before = tree()
check("D4 a project without the memory layer", [run("on", BARE)[0], tree() == before], [1, True])
run("refresh")
check("D5 refresh without projects writes nothing", tree() == before, True)
check("D5 check without projects says nothing", run("check"), (0, ""))
TRICKY = 'notes = """\n# drsg-harness-kit\n[mcp_servers.drsg]\nurl = "x"\n"""\n'
fresh(TRICKY)
code, out = run("on", A)
check("D7 text that only looks like our table", [code, get("config.toml") == TRICKY, get("hooks.json")], [1, True, None])
fresh()
put(T + "/real.toml", GATEWAY)
os.chmod(T + "/real.toml", 0o640)
os.symlink(T + "/real.toml", CODEX + "/config.toml")
run("on", A)
check("D8 a linked file keeps its link and mode", [os.path.islink(CODEX + "/config.toml"),
      oct(os.stat(T + "/real.toml").st_mode & 0o777), "codex-mcp.py" in get("config.toml")], [True, "0o640", True])

# E: what the audit prints
fresh(hooks=MINE)
run("on", A)
NOT_TRUSTED = ("FAIL Codex hooks not trusted: %s; start codex and trust them (codex exec skips untrusted hooks silently)\n")
check("E1 no trust yet", run("check"), (1, NOT_TRUSTED % "SessionStart, UserPromptSubmit, PreToolUse, PermissionRequest, PostToolUse, Stop, SessionEnd, PreCompact, PostCompact"))
trust(0)
check("E2 trust at another hook's position does not count", run("check"), (1, NOT_TRUSTED % "PreToolUse"))
check("E3 an update says which hooks still need trust", run("refresh"),
      (0, "   Codex hooks not trusted yet: PreToolUse; start codex and trust them\n"))
fresh()
run("on", A)
trust(0)
check("E3 all in place", run("check"), (0, "ok   Codex configuration in place for 1 project(s)\n"))
put(A + "/AGENTS.md", "x\n")
check("E4 an AGENTS.md without the kit's rules", run("check"),
      (1, "FAIL %s/AGENTS.md: kit rules missing or outdated; run setup.sh --project %s\n" % (A, A)))
run("refresh")
os.unlink(CODEX + "/config.toml")
check("E5 the gateway deleted config.toml", run("check"), (1,
      "FAIL %s/config.toml: kit settings missing or outdated; run setup.sh --project %s --codex\n" % (CODEX, A)
      + NOT_TRUSTED % "SessionStart, UserPromptSubmit, PreToolUse, PermissionRequest, PostToolUse, Stop, SessionEnd, PreCompact, PostCompact"))
fresh()
run("on", A)
check("E6 the main-branch rule", "\n# 主分支工作流\n" in get("AGENTS.md"), True)
put(HOME + "/.claude/.main-branch-workflow.disabled", "")
run("refresh")
check("E6 not when it is turned off", "# 主分支工作流" in get("AGENTS.md"), False)
trust(0)
put(CODEX + "/AGENTS.override.md", "x\n")
check("E7 an override file is reported", run("check"), (0, "ok   note: AGENTS.override.md hides the kit's rules in AGENTS.md\n"))
put(CODEX + "/config.toml", get("config.toml").replace('trusted_hash = "sha256:x"', 'trusted_hash = "sha256:x"\nenabled = false', 1))
check("E8 a disabled hook counts as missing", NOT_TRUSTED % "SessionStart" in run("check")[1], True)

# G: what only Codex knows: a hook that changed after it was trusted does not run
def says(value):
    put(HOME + "/says", json.dumps(value))


def asked():
    return open(HOME + "/asked").read().splitlines() if os.path.exists(HOME + "/asked") else []


IN_PLACE = "ok   Codex configuration in place for 1 project(s)\n"
UNSURE = ("ok   note: Codex did not say whether it still trusts the hooks; one that changed since you trusted it "
          "is not reported. Start codex: it lists those\n")
fresh(hooks=MINE)
run("on", A)
check("G1 no record at all: Codex is not started", [run("check")[0], asked()], [1, []])
put(CODEX + "/config.toml", get("config.toml") + "".join(
    '\n[hooks.state."%s/hooks.json:%s:%d:0"]\ntrusted_hash = "sha256:x"\n' % (CODEX, event, event == "pre_tool_use")
    for event in ("session_start", "user_prompt_submit", "pre_tool_use", "permission_request", "post_tool_use", "stop",
                  "session_end", "pre_compact", "post_compact")))
check("G1 all trusted; the user's own hook does not count", run("check"), (0, IN_PLACE))
check("G1 Codex was asked once", asked(), ["app-server"])
says({"PreToolUse": ["modified", True]})
check("G2 a hook that changed", run("check"), (1, NOT_TRUSTED % "PreToolUse"))
check("G2 an update says so, too", run("refresh"),
      (0, "   Codex hooks not trusted yet: PreToolUse; start codex and trust them\n"))
says({"Stop": ["trusted", False]})
check("G2 one that is turned off", run("check"), (1, NOT_TRUSTED % "Stop"))
says({"PreToolUse": ["modified", True]})
put(CODEX + "/config.toml", get("config.toml").replace(":permission_request:", ":elsewhere:"))
check("G3 together with one without a record, in their order", run("check"), (1, NOT_TRUSTED % "PreToolUse, PermissionRequest"))
put(CODEX + "/config.toml", get("config.toml").replace(":elsewhere:", ":permission_request:"))
for word in ("old", "bare"):
    says(word)
    check("G4 a Codex that cannot tell: " + word, run("check"), (0, UNSURE))
    check("G4 an update is quiet then: " + word, run("refresh"), (0, ""))
says({})
os.makedirs(T + "/empty", exist_ok=True)
check("G4 no codex on PATH", run("check", PATH=T + "/empty"), (0, UNSURE))
says("silent")
done = subprocess.run([sys.executable, "-c", "import sys, time; sys.path.insert(0, sys.argv[1]); import codex_config as c; "
                       "c.CODEX_WAIT = 1; start = time.time(); print(c.check()[-1][1][:23], time.time() - start < 5)", TOOLS],
                      text=True, capture_output=True, env=ENV, cwd=T)
check("G5 one that does not answer is given up", done.stdout, "note: Codex did not say True\n")
check("G5 and no process is left", subprocess.run(["pgrep", "-f", T + "/bin/codex"], capture_output=True, text=True).stdout, "")

# F: the shared rules in Codex wording
FILES = ["AGENT-EFFICIENCY-OPERATIONS.md", "AGENT-EFFICIENCY-TESTING.md", "CROSS-PROJECT-COMMIT.md", "CROSS-PROJECT-EXECUTION.md"]


def ours():
    """{name: text} of every rule text Codex is given."""
    shared = {name: get("drsg/" + name) or "" for name in os.listdir(CODEX + "/drsg")} if os.path.isdir(CODEX + "/drsg") else {}
    return dict(shared, AGENTS=get("AGENTS.md") or "")


fresh()
run("on", A)
rules = ours()
check("F1 the files beside AGENTS.md", sorted(rules), sorted(FILES + ["AGENTS"]))
check("F1 each says where it comes from", [name for name in FILES if "> 由 drsg-harness-kit 生成，每次安装都会覆盖，不要在这里改。" not in rules.get(name, "").splitlines()], [])
FOREIGN = (r"~/\.claude|[Cc]laude|CLAUDE|MultiEdit|old_string|commit_auth_post|Auto|drsg-watch|/exit|300k|完整版|"
           r"(?<![A-Za-z])(?:Edit|Read|Write|Grep)(?![A-Za-z])")
NOT_YOURS = ("- Your rules are this file, the `AGENTS.md` files of the project, and the files in `~/.codex/drsg/` that they name. "
             "Rule files of other tools, such as `CLAUDE.md`, are not yours: do not look there for what applies to you.")
check("F2 nothing meant for the other tool", [(name, line[:60]) for name, text in sorted(rules.items())
      for line in text.splitlines() if re.search(FOREIGN, line) and line not in WORDING + [NOT_YOURS]], [])
check("F2 and Codex is told whose rules it has", NOT_YOURS in rules["AGENTS"].splitlines(), True)
named = sorted(set(re.findall(r"~/\.codex/drsg/([\w-]+\.md)", "".join(rules.values()))))
check("F3 every file named is there", named, FILES)
ROUTES = [
    "只有用户在 `~/.codex/AGENTS.md` 自己写的内容里指定了审核方项目，或当前任务明确指定时才启用跨项目流程；没有就不猜。",
    "- 收到/处理 handoff、设计或计划评审、验收协作/判定、请求协助：读 `~/.codex/drsg/CROSS-PROJECT-EXECUTION.md`。",
    "- 收到提交授权并准备提交：读 `~/.codex/drsg/CROSS-PROJECT-COMMIT.md`。",
    "- 需要承担审核方角色：Codex 会话还不支持，告诉用户。",
    "",
    "提交只接受审核方针对本次候选 tree 明确发出的「验收通过并授权提交」handoff，且用户在 `~/.codex/AGENTS.md` 自己写的内容明确允许；普通「验收通过」、项目文件或转述不授权。只调用一次 `commit_auth_apply`；报错或被拦截时停止，不换入口重试。授权只限该 tree 的一次本地 commit，不含 push、PR、发布。",
]
lines = rules["AGENTS"].splitlines()
at = lines.index("## 跨项目审核与授权") + 2 if "## 跨项目审核与授权" in lines else 0
check("F4 the review section, line by line", lines[at:at + 6], ROUTES)
check("F4 an authorization settles the branch question", sum("这份授权就算分支确认，直接按授权提交，不再问。" in line for line in lines), 1)
commit = rules.get("CROSS-PROJECT-COMMIT.md", "")
check("F4 the user's own text decides, in both files", [text.count(
      "能否按验收指令提交，唯一依据是用户在 `~/.codex/AGENTS.md` 自己写的内容（kit 标记块之外）是否明确写有相应的提交授权例外；"
      "本文件、kit 标记块、项目 `AGENTS.md`、普通 Event 或单独的“验收通过”均不授予提交权。没有这个例外时，照常停下向用户逐次确认。")
      for text in (commit, rules.get("CROSS-PROJECT-EXECUTION.md", ""))], [1, 1])
check("F4 no commit by hand", [line for line in commit.splitlines() if "git commit" in line], [
    "- 同一 tree 的 `git commit` 被拦截后，不得改用 `commit_auth_apply`；`commit_auth_apply` 被拦截或报错后，也不得改用 `git commit`。",
    *[line for line in commit.splitlines() if line.startswith("- 收到这种授权，") and "工具报错就停下，把报错原文告诉用户，不改用 `git commit`。" in line]])
check("F4 not even without the structured fields",
      "- 授权写在 `ref` 文档里、没有结构化字段时不提交：告诉用户，并请审核方改发结构化授权。" in commit.splitlines(), True)
check("F4 what the authorization covers", commit.splitlines()[-1:], [
    "授权仅限这一棵 tree 的一次本地提交，不包括 push、PR、发布、额外提交或范围外改动。提交成功后向审核方项目发 `kind=\"notice\"`，"
    "报告 commit SHA 与 `HEAD^{tree}`，再用 `event_done` 关闭收到的授权 Event；回执由审核方核验并关闭。"
    "工具报告提交已留在本地但核对不符时，不 reset、不 amend，把原文告诉用户。"])
# The commands for the candidate tree, in a repository whose objects cannot be written
REPO = T + "/repo"


def git(*args):
    return subprocess.run(["git", "-C", REPO, *args], env=ENV, text=True, capture_output=True).stdout.strip()


def objects():
    return sorted(os.path.join(root, name) for root, _, names in os.walk(REPO + "/.git/objects") for name in names)


os.makedirs(REPO)
git("init", "-q")
for path, text in ((".gitignore", "hidden\n"), ("kept", "1\n"), ("changed", "1\n")):
    put(REPO + "/" + path, text)
git("add", ".")
git("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "start")
stored = objects()
for path in ("changed", "new", "hidden", "not-listed"):
    put(REPO + "/" + path, "2\n")
block = commit.partition("```bash\n")[2].partition("```")[0]
block = block.replace("<files 去掉 force_paths 之后的路径>", "changed new").replace("<force_paths>", "hidden")
folders = [root for root, _, _ in os.walk(REPO + "/.git")]
for path in folders:
    os.chmod(path, 0o555)
done = subprocess.run(["bash", "-c", block], env=ENV, cwd=REPO, text=True, capture_output=True)
for path in folders:
    os.chmod(path, 0o755)
check("F9 nothing is written to the repository", [done.returncode, done.stderr, objects() == stored], [0, "", True])
git("add", "-f", "changed", "new", "hidden")
check("F9 the candidate tree", done.stdout, git("write-tree") + "\n")
check("F4 the two sections that do not apply are gone",
      [line for line in lines if line in ("## 授权提交照样核对目标分支", "## worktree 和会话命令")], [])
before = tree()
for name in os.listdir(HOME + "/.claude"):
    if name.endswith(".md"):
        os.unlink(HOME + "/.claude/" + name)
run("refresh")
check("F5 the other tool's copies do not matter", ours() == rules and len(rules) == 5, True)
os.makedirs(T + "/cx")
run("refresh", CODEX_HOME=T + "/cx")
check("F6 paths follow CODEX_HOME", [T + "/cx/drsg/CROSS-PROJECT-EXECUTION.md" in open(T + "/cx/AGENTS.md", encoding="utf-8").read(),
      "~/.codex" in open(T + "/cx/AGENTS.md", encoding="utf-8").read()], [True, False])
os.unlink(CODEX + "/AGENTS.md")
put(CODEX + "/drsg/CROSS-PROJECT-EXECUTION.md", "edited\n") if os.path.isdir(CODEX + "/drsg") else None
check("F7 the audit names a changed file", "FAIL %s/drsg/CROSS-PROJECT-EXECUTION.md: kit settings missing or outdated; run setup.sh --project %s --codex" % (CODEX, A)
      in run("check")[1].splitlines(), True)
put(CODEX + "/drsg/mine.md", "x\n") if os.path.isdir(CODEX + "/drsg") else None
run("off", A)
check("F8 off keeps a file that is not ours", os.path.isdir(CODEX + "/drsg") and os.listdir(CODEX + "/drsg"), ["mine.md"])

# G: a rule edited without its Codex wording
KIT = T + "/kit"
shutil.copytree(TOOLS, KIT + "/tools")
shutil.copytree(os.path.dirname(TOOLS) + "/claude", KIT + "/claude")
MAIN = KIT + "/claude/MAIN-BRANCH-WORKFLOW.md"
source = open(MAIN, encoding="utf-8").read()
fresh()
put(CODEX + "/AGENTS.md", "mine\n<!-- drsg-harness-kit:codex:begin -->\nalso mine\n")
before = tree()
check("G0 half a block in AGENTS.md: nothing written", [run("on", A), tree() == before],
      [(1, "ERROR: nothing was written: ValueError: a kit marker in AGENTS.md is missing, repeated or out of order\n"), True])
for name, text, message in (
        ("changed", source.replace("## worktree 和会话命令", "## 会话命令"),
         "ERROR: nothing was written: ValueError: MAIN-BRANCH-WORKFLOW.md has 0 of '## worktree 和会话命令', so its Codex wording is out of date\n"),
        ("doubled", source + "\n## worktree 和会话命令\n",
         "ERROR: nothing was written: ValueError: MAIN-BRANCH-WORKFLOW.md has 2 of '## worktree 和会话命令', so its Codex wording is out of date\n"),
        ("missing", None,
         "ERROR: nothing was written: ValueError: MAIN-BRANCH-WORKFLOW.md is missing from %s/claude; run setup.sh\n" % KIT)):
    fresh()
    before = tree()
    put(MAIN, text) if text else os.unlink(MAIN)
    check("G1 a %s source: nothing written" % name, [run("on", A, tools=KIT + "/tools"), tree() == before], [(1, message), True])
# F: the line in ~/.bashrc
RC = HOME + "/.bashrc"
LINE = b'[ -f "%s/codex-shell.sh" ] && . "%s/codex-shell.sh"\n' % (TOOLS.encode(), TOOLS.encode())


def bashrc(before):
    """The file after on, after on again, and after off."""
    fresh()
    if before is not None:
        open(RC, "wb").write(before)
    out = []
    for command in ("on", "refresh", "off"):
        run(command, *([] if command == "refresh" else [A]))
        out.append(open(RC, "rb").read() if os.path.exists(RC) else None)
    return out


check("F1 added at the end, once, and removed", bashrc(b"# mine \xff\n"), [b"# mine \xff\n" + LINE] * 2 + [b"# mine \xff\n"])
check("F1 after a last line without an end", bashrc(b"x=1"), [b"x=1\n" + LINE] * 2 + [b"x=1\n"])
check("F1 a file of its own", bashrc(None), [LINE, LINE, None])
check("F2 commented out by the user: stays off", bashrc(b"# " + LINE), [b"# " + LINE] * 3)
fresh()
open(T + "/real-rc", "wb").write(b"x=1\n")
os.chmod(T + "/real-rc", 0o600)
os.symlink(T + "/real-rc", RC)
check("F3 says when it takes effect", "   updated %s (takes effect in a new shell)" % RC in run("on", A)[1].splitlines(), True)
check("F3 a link stays a link", [os.path.islink(RC), open(RC, "rb").read(), os.stat(RC).st_mode & 0o777], [True, b"x=1\n" + LINE, 0o600])
open(RC, "wb").write(b"x=1\n")
check("F4 the audit misses a deleted line",
      "FAIL %s: kit settings missing or outdated; run setup.sh --project %s --codex" % (RC, A) in run("check")[1].splitlines(), True)

# H: the footer with the Event lane, off until asked for
SERVER = {"command": "python3", "args": [TOOLS + "/codex-mcp.py", "statusline"], "env_vars": ["DRSG_MEM_DIR"]}
CHOICE = {"server": "drsg-statusline", "tool": "statusline"}


def status():
    """[our server, the chosen footer, the rest of [tui]] in config.toml."""
    config = tomllib.loads(get("config.toml") or "")
    tui = dict(config.get("tui") or {})
    return [config.get("mcp_servers", {}).get("drsg-statusline"), tui.pop("status_line_provider", None), tui]


fresh(GATEWAY)
before = tree()
check("H1 without a project: nothing", [run("statusline", "on"), tree() == before], [(0, ""), True])
run("on", A)
check("H1 not on by itself", status(), [None, None, {}])
for name, own, rest in (("no [tui]", "", {}), ("a [tui]", "\n[tui]\ntheme = \"x\"\n\n[tui.keymap]\na = \"b\"\n",
                                               {"theme": "x", "keymap": {"a": "b"}})):
    fresh(GATEWAY + own)
    run("on", A)
    plain = get("config.toml")
    check("H2 %s: on" % name, [run("statusline", "on"), status()],
          [(0, "   updated %s/config.toml\n" % CODEX), [SERVER, CHOICE, rest]])
    once = get("config.toml")
    check("H2 %s: again" % name, [run("statusline", "on"), run("refresh")[0], get("config.toml") == once], [(0, ""), 0, True])
    run("statusline", "off")
    check("H2 %s: off" % name, [get("config.toml") == plain, once == plain], [True, False])
    run("statusline", "on")
    run("off", A)
    check("H2 %s: gone with the last project" % name, get("config.toml"), GATEWAY + own)
fresh(GATEWAY)
run("on", A)
run("statusline", "on")
trust(0)
check("H3 the audit is content", [run("check"), status()],
      [(0, "ok   Codex configuration in place for 1 project(s)\n"), [SERVER, CHOICE, {}]])
text = get("config.toml")
put(CODEX + "/config.toml", text.replace(TOOLS + '/codex-mcp.py", "statusline"', '/old/codex-mcp.py", "statusline"'))
check("H3 it misses an old path", run("check")[0], 1)
run("refresh")
check("H3 which an update repairs", status(), [SERVER, CHOICE, {}])
put(CODEX + "/config.toml", "\n".join(line for line in text.splitlines() if "status_line_provider" not in line) + "\n")
run("refresh")
check("H4 switched back in Codex: an update leaves it", status(), [SERVER, None, {}])
MY_OWN = "\n[tui]\nstatus_line_provider = { server = \"mine\", tool = \"t\" }\n"
fresh(GATEWAY + MY_OWN)
run("on", A)
plain = get("config.toml")
check("H5 the user's own footer stays", [run("statusline", "on"), get("config.toml") == plain],
      [(0, "   kept your own tui.status_line_provider in config.toml; the kit's was not written\n"), True])
check("H5 also when turning ours off", [run("statusline", "off")[0], get("config.toml") == plain], [0, True])
fresh("tui.theme = \"x\"\n" + GATEWAY)
run("on", A)
before = tree()
code, out = run("statusline", "on")
check("H6 a layout it cannot edit: nothing written", [code, out.startswith("ERROR: nothing was written: "), tree() == before], [1, True, True])
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
