#!/usr/bin/env bash
# codex_config.py on / off / refresh / check against the config.toml shapes that
# Codex and claude-code-router write. The last line is "PASS n/n".
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import json, os, shutil, subprocess, sys, tomllib

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
total = good = 0
HOME, CODEX, MEM, SECRET = T + "/home", T + "/home/.codex", T + "/mem", "fake-value"
A, B, BARE = T + "/a", T + "/b", T + "/bare"
ENV = {"PATH": os.environ["PATH"], "HOME": HOME, "DRSG_MEM_DIR": MEM, "PYTHONDONTWRITEBYTECODE": "1"}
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


def run(*args):
    done = subprocess.run([sys.executable, TOOLS + "/codex_config.py"] + list(args), text=True,
                          capture_output=True, env=ENV, cwd=T)
    return done.returncode, done.stdout + done.stderr


def fresh(config=None, hooks=None, agents=None):
    for path in (HOME, MEM):
        shutil.rmtree(path, ignore_errors=True)
    for path in (CODEX, MEM, HOME + "/.claude/skills/codegraph", A + "/.drsg", B + "/.drsg", BARE):
        os.makedirs(path, exist_ok=True)
    for path in (A, B):
        open(path + "/.drsg/env", "w").close()
    put(MEM + "/env", "\n".join(("DRSG_TOKEN=" + SECRET, "DRSG_API=http://127.0.0.1:7711/rpc", "")))
    put(HOME + "/.claude/AGENT-EFFICIENCY.md", "EFFICIENCY-RULE\n")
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
            for event in ("session_start", "user_prompt_submit", "pre_tool_use")]
    put(CODEX + "/config.toml", get("config.toml") + "".join(rows))


# A: a first install next to a gateway's file
MINE = json.dumps({"hooks": {"PreToolUse": [{"hooks": [{"type": "command", "command": "mine"}]}]}, "description": "d"})
fresh(GATEWAY, MINE, "# My rules\n")
start = tree()
check("A1 exit code", run("on", A)[0], 0)
config = tomllib.loads(get("config.toml"))
servers = config.pop("mcp_servers")
limits = [config.pop("project_doc_fallback_filenames"), config.pop("project_doc_max_bytes")]
check("A2 the gateway's values are unchanged", config, tomllib.loads(GATEWAY))
check("A2 its comments too", [line for line in GATEWAY.splitlines() if line not in get("config.toml").splitlines()], [])
check("A3 instruction limits", limits, [["CLAUDE.md"], 131072])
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
      [("PreToolUse", "^(Bash|apply_patch)$", "python3 %s/codex-hook.py PreToolUse" % TOOLS),
       ("SessionStart", "startup|resume|clear|compact", "python3 %s/codex-hook.py SessionStart" % TOOLS),
       ("UserPromptSubmit", None, "python3 %s/codex-hook.py UserPromptSubmit" % TOOLS)])
check("A5 the briefing is not cut", hooks["hooks"]["SessionStart"][0]["hooks"][0].get("additionalContextLimit"), 0)
agents = get("AGENTS.md")
WORDING = [
    "- Commit, push or open a pull request only when the user asked for it in this session. If they did not, finish the work and ask first. If they did, run the command without asking again in chat: the session's approval mode checks it, by automatic review or by asking the user. The question about committing on a non-default branch in the rules below still applies.",
    "- Write these commands as plain words: `git commit ...`, `git push ...`, `gh pr create ...`. For another directory set the command's working directory; `git -C DIR commit` also works, a hook runs it as `cd DIR && git commit`. When a hook denies another spelling, run the plain one it names right away: that is the intended fix, not a retry of a blocked command, and needs no new permission.",
    "- No review verdict authorizes a commit in a Codex session, not even one that says it does. The authorized-commit steps in the rules below (`commit_auth_apply`, checking the tree and parent of an authorization) do not apply here.",
]
check("A6 commit wording", [line for line in agents.splitlines() if "commit" in line][:3], WORDING)
check("A6 instructions", [agents.startswith("# My rules\n"), "EFFICIENCY-RULE" in agents, "MAIN-BRANCH" in agents], [True, True, False])
check("A6 rule reasons", [line.strip() for line in (get("rules/drsg.rules") or "").splitlines() if "justification" in line],
      ['justification = "Only when the user asked for this commit or push in this session",',
       'justification = "Only when the user asked for this pull request in this session",'])
check("A6 rules file", "\"commit\", \"push\"" in (get("rules/drsg.rules") or ""), True)
link = HOME + "/.agents/skills/codegraph"
check("A6 skill link", os.path.islink(link) and os.readlink(link), HOME + "/.claude/skills/codegraph")
once = tree()
run("on", A)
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
      [{"/p": {"trust_level": "trusted"}}, 3, False])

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
check("E1 no trust yet", run("check"), (1, NOT_TRUSTED % "SessionStart, UserPromptSubmit, PreToolUse"))
trust(0)
check("E2 trust at another hook's position does not count", run("check"), (1, NOT_TRUSTED % "PreToolUse"))
fresh()
run("on", A)
trust(0)
check("E3 all in place", run("check"), (0, "ok   Codex configuration in place for 1 project(s)\n"))
put(A + "/AGENTS.md", "x\n")
check("E4 AGENTS.md hides CLAUDE.md", run("check"), (0, "ok   note: %s has AGENTS.md, so Codex does not read its CLAUDE.md\n" % A))
os.unlink(A + "/AGENTS.md")
os.unlink(CODEX + "/config.toml")
check("E5 the gateway deleted config.toml", run("check"), (1,
      "FAIL %s/config.toml: kit settings missing or outdated; run setup.sh --codex %s\n" % (CODEX, A)
      + NOT_TRUSTED % "SessionStart, UserPromptSubmit, PreToolUse"))
fresh()
put(HOME + "/.claude/MAIN-BRANCH-WORKFLOW.md", "MAIN-BRANCH-RULE\n")
run("on", A)
check("E6 the main-branch rule", "MAIN-BRANCH-RULE" in get("AGENTS.md"), True)
put(HOME + "/.claude/.main-branch-workflow.disabled", "")
run("refresh")
check("E6 not when it is turned off", "MAIN-BRANCH-RULE" in get("AGENTS.md"), False)
trust(0)
put(CODEX + "/AGENTS.override.md", "x\n")
check("E7 an override file is reported", run("check"), (0, "ok   note: AGENTS.override.md hides the kit's rules in AGENTS.md\n"))
put(CODEX + "/config.toml", get("config.toml").replace('trusted_hash = "sha256:x"', 'trusted_hash = "sha256:x"\nenabled = false', 1))
check("E8 a disabled hook counts as missing", NOT_TRUSTED % "SessionStart" in run("check")[1], True)
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
