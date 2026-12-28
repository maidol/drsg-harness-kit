#!/usr/bin/env bash
# A project's AGENTS.md: which blocks it gets, what stays, git, refusals, removal.
# The last line is "PASS n/n".
set -u
unset CLAUDE_CONFIG_DIR CLAUDE_SKILLS_DIR CLAUDE_PROJECT_DIR CODEX_HOME DRSG_MEM_DIR DRSG_GRAPHS XDG_CONFIG_HOME
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import json, os, re, shutil, subprocess, sys, tomllib

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
total = good = 0
HOME, MEM, P, REVIEWER = T + "/home", T + "/home/.drsg-memory", T + "/repo/demo", T + "/reviewer"
MD, CLAUDE = P + "/AGENTS.md", P + "/CLAUDE.md"
ENV = {"PATH": os.environ["PATH"], "HOME": HOME, "PYTHONDONTWRITEBYTECODE": "1", "GIT_CONFIG_NOSYSTEM": "1"}
OUTDATED = "FAIL %s: kit rules missing or outdated; run setup.sh --project %s" % (MD, P)


def check(name, got, want):
    global total, good
    total += 1
    good += got == want
    print("ok   " + name if got == want else "FAIL %s: got %r want %r" % (name, got, want))


def sh(*command, **env):
    done = subprocess.run(command, text=True, capture_output=True, env=dict(ENV, **env), cwd=T)
    return done.returncode, done.stdout + done.stderr


def run(*args, tools=TOOLS):
    return sh(sys.executable, tools + "/codex_config.py", *args)


def said(out):
    return [line.strip() for line in out[1].splitlines() if "AGENTS.md" in line and "/.codex/" not in line]


def git(*args):
    return sh("git", "-C", P, *args)[1]


def put(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="") as stream:
        stream.write(text)


def get(path):
    try:
        with open(path, encoding="utf-8", newline="") as stream:
            return stream.read()
    except FileNotFoundError:
        return None


def fresh(agents=None, claude=None, ignored=False, reviewer=False, graph=False, tracked=False):
    for path in (HOME, T + "/repo", REVIEWER):
        shutil.rmtree(path, ignore_errors=True)
    os.makedirs(REVIEWER)
    put(P + "/.drsg/env", "")
    put(P + "/.gitignore", "/CLAUDE.md\n" if ignored else "")
    put(MEM + "/env", "DRSG_API=http://127.0.0.1:1/rpc\n")
    if reviewer:
        put(MEM + "/commit-auth.json", json.dumps({"reviewer": REVIEWER}))
    if graph:
        put(MEM + "/graphs", "# note\n" + P + "\n")
    if agents is not None:
        put(MD, agents)
    if claude is not None:
        put(CLAUDE, claude)
    sh("git", "init", "-q", P)
    if tracked:
        git("add", "AGENTS.md")


def names(text):
    return re.findall(r"<!-- (?:BEGIN )?(drsg-[\w:-]+(?=:begin -->)|DRSG COMPACT INSTRUCTIONS(?= -->))", (text or "").replace("<!-- END", ""))


ALL = ["drsg-memory:events", "DRSG COMPACT INSTRUCTIONS", "drsg-memory:superpowers-docs", "drsg-codegraph"]
TWO = ALL[:2]

# H: what is written
fresh(ignored=True, reviewer=True, graph=True, claude="CLAUDE-ONLY-TEXT\n")
out = run("on", P)
text = get(MD) or ""
check("H1 four blocks, in this order", names(text), ALL)
check("H1 what is said", [out[0], said(out)], [0, ["created %s (ignored by git, like CLAUDE.md)" % MD]])
check("H1 nothing from CLAUDE.md, and it is unchanged", ["CLAUDE-ONLY" in text, get(CLAUDE)], [False, "CLAUDE-ONLY-TEXT\n"])
FOREIGN = r"~/\.claude|[Cc]laude|CLAUDE|drsg-watch|plane: |startup|@[A-Z]+@|\{\{|(?<![A-Za-z])(?:Edit|Read|Write|Bash)(?![A-Za-z])"
EVENT_LINE = "- In agent sessions, never run `event.py` via Bash."
check("H2 nothing meant for the other tool", [line for line in text.replace(TOOLS, "").replace(T, "").splitlines()
      if re.search(FOREIGN, line) and line != EVENT_LINE], [])
check("H2 the code graph's names", [line for line in text.splitlines() if "Every call must" in line or "(start here)" in line],
      ['**Every call must pass `repo: "demo"`.** That also picks the plane, so never', "| who calls X / all of X at once | `graph_context` (start here) |"])
check("H2 how to make them again", [line for line in text.splitlines() if "regenerate with" in line], ["<!-- regenerate with `setup.sh --project %s` -->" % P])
check("H2 the archive rule", [line[:58] for line in text.splitlines() if line.startswith(("- 实施计划", "写这些归档文件"))],
      [("- 实施计划：`%s/reviews/demo/docs/superpowers/plans/`" % REVIEWER)[:58], "写这些归档文件用 `apply_patch`，不用 shell 的 heredoc 或重定向。带审核方仓库路径的 shell"[:58]])
check("H3 one blank line between blocks", re.findall(r" -->\n(\n*)<!-- (?:drsg-memory|drsg-codegraph:begin|BEGIN)", text), ["\n"] * 3)
check("H3 an ordinary file mode", oct(os.stat(MD).st_mode & 0o777) if text else None, "0o644")
again = run("on", P)
check("H4 a second run changes nothing and says nothing", [get(MD) == text != "", said(again)], [True, []])
put(CLAUDE, "other\n")
run("refresh")
os.unlink(CLAUDE)
run("refresh")
check("H4 nor does what happens to CLAUDE.md", get(MD) == text != "", True)
fresh()
run("on", P)
check("H5 no reviewer and no graph: two blocks", names(get(MD)), TWO)

# I: what is the user's stays
MINE = "# Mine\r\n\r\ntext \u00e9\n"
fresh(agents=MINE, tracked=True)
os.chmod(MD, 0o600)
out = run("on", P)
text = get(MD)
check("I1 added after the user's text", [text.startswith(MINE + "\n<!-- drsg-memory:events:begin -->\n"), names(text)], [True, TWO])
check("I1 a tracked file is mentioned", said(out), ["updated %s; the change shows in git diff" % MD])
check("I1 its mode is kept", oct(os.stat(MD).st_mode & 0o777), "0o600")
put(MD, text.replace("an `Event`, not a `Fact`", "OLD") + "\nafter\n")
check("I2 the audit sees an outdated block", OUTDATED in run("check")[1].splitlines(), True)
out = run("refresh")
check("I2 only the text between markers is replaced", get(MD), text + "\nafter\n")
put(MD, text)
run("off", P)
check("I3 off gives the file back byte for byte", get(MD), MINE)
with open(MD, "wb") as stream:
    stream.write(b"\xff\xfe not utf-8\n")
run("on", P)
run("off", P)
check("I4 so for bytes that are not text", open(MD, "rb").read(), b"\xff\xfe not utf-8\n")

# J: git
fresh(ignored=True)
exclude = P + "/.git/info/exclude"
put(exclude, "mine")
run("on", P)
check("J1 excluded like CLAUDE.md, on this machine only", [get(exclude), get(P + "/.gitignore"), "AGENTS.md" in git("status", "--short")],
      ["mine\n# drsg-harness-kit\n/AGENTS.md\n", "/CLAUDE.md\n", False])
run("off", P)
check("J1 off removes the file and the line", [get(MD), get(exclude)], [None, "mine\n"])
fresh()
before = get(exclude)
out = run("on", P)
check("J2 CLAUDE.md not ignored: left to the user", [said(out), get(exclude) == before], [["created %s; git does not ignore it" % MD], True])
fresh(ignored=True)
shutil.rmtree(P + "/.git")
sh("git", "init", "-q", T + "/repo")
run("on", P)
check("J3 a project below the repository's root", (get(T + "/repo/.git/info/exclude") or "").endswith("# drsg-harness-kit\n/demo/AGENTS.md\n"), True)
fresh(ignored=True)
shutil.rmtree(P + "/.git")
out = run("on", P)
check("J4 no repository at all", [out[0], said(out)], [0, ["created %s; git does not ignore it" % MD]])

# K: left alone, and why
SAME = "it is the same file as CLAUDE.md; make it a file of its own; then run setup.sh --project %s" % P
BROKEN = "a kit marker in it is missing, repeated or out of order; repair it; then run setup.sh --project %s" % P


def refused(name, reason):
    before = get(MD), get(CLAUDE)
    out = run("on", P)
    check(name + ": says why", [out[0], said(out)], [0, ["WARNING: %s not changed: %s" % (MD, reason)]])
    check(name + ": nothing changed", (get(MD), get(CLAUDE)) == before, True)
    check(name + ": the audit says it too", "FAIL %s has no current kit rules: %s" % (MD, reason) in run("check")[1].splitlines(), True)


IMPORT = "# X\n\n@AGENTS.md\n"
fresh(agents="# Mine\n", claude=IMPORT)
out = run("on", P)
check("K1 imported: both files stay, nothing to say", [out[0], said(out), get(MD), get(CLAUDE)], [0, [], "# Mine\n", IMPORT])
check("K1 imported: the audit is content", [line for line in run("check")[1].splitlines() if MD in line], [])
fresh(agents="# Mine\n")
run("on", P)
put(CLAUDE, IMPORT)
check("K1 imported later: the audit sees the blocks", OUTDATED in run("check")[1].splitlines(), True)
run("refresh")
check("K1 imported later: the blocks are taken out", get(MD), "# Mine\n")
fresh(claude=IMPORT)
run("on", P)
check("K1 imported, but there is no such file: none is made", get(MD), None)
fresh(agents="# Mine\n", claude="See `@AGENTS.md` and @docs/AGENTS.md and me@AGENTS.md\n")
run("on", P)
check("K1 other mentions are no import", names(get(MD)), TWO)
fresh(claude="# Mine\n")
os.symlink("CLAUDE.md", MD)
refused("K2 one file under both names", SAME)
run("off", P)
check("K2 off leaves it too", [get(CLAUDE), os.path.islink(MD)], ["# Mine\n", True])
fresh()
put(T + "/elsewhere.md", "x\n")
os.symlink(T + "/elsewhere.md", MD)
refused("K3 a link out of the project", "it links to a file outside the project")
check("K3 and the target is untouched", get(T + "/elsewhere.md"), "x\n")
BEGIN, END = "<!-- drsg-memory:events:begin -->", "<!-- drsg-memory:events:end -->"
for name, bad in (("end missing", BEGIN + "\nx\n"), ("repeated", (BEGIN + "\n" + END + "\n") * 2), ("reversed", END + "\n" + BEGIN + "\n")):
    fresh(agents=bad)
    refused("K4 marker " + name, BROKEN)

# L: the same switches as CLAUDE.md
fresh(reviewer=True)
run("on", P)
check("L0 three blocks", names(get(MD)), ALL[:3])
KIT = MEM + "/tools"
shutil.copytree(TOOLS, KIT)
shutil.copytree(os.path.dirname(TOOLS) + "/claude", MEM + "/claude")
run("on", P, tools=KIT)


def option(name):
    return sh("bash", TOOLS + "/install.sh", name, P)[0], names(get(MD))


check("L1 --no-superpowers-docs", option("--no-superpowers-docs"), (0, TWO))
check("L1 --superpowers-docs", option("--superpowers-docs"), (0, ALL[:3]))
check("L2 --no-compact-instructions", option("--no-compact-instructions"), (0, ALL[2:3]))
check("L2 --compact-instructions", [option("--compact-instructions")[0], sorted(names(get(MD)))], [0, sorted(ALL[:3])])

# M: Codex no longer reads CLAUDE.md
OLD = 'project_doc_fallback_filenames = ["CLAUDE.md"]'
fresh()
put(HOME + "/.codex/config.toml", OLD + "  # drsg-harness-kit\nmodel = \"m\"\n")
run("on", P)
config = tomllib.loads(get(HOME + "/.codex/config.toml"))
check("M1 our old setting is removed", ["project_doc_fallback_filenames" in config, config["model"]], [False, "m"])
fresh()
put(HOME + "/.codex/config.toml", OLD + "\n")
run("on", P)
NOTE = ("ok   note: project_doc_fallback_filenames in config.toml makes Codex read CLAUDE.md where there is no AGENTS.md")
check("M2 the user's own stays and is mentioned", [OLD in get(HOME + "/.codex/config.toml").splitlines(), NOTE in run("check")[1].splitlines()], [True, True])

# N: a template edited without its Codex wording
fresh(graph=True, reviewer=True)
shutil.copytree(os.path.dirname(TOOLS) + "/claude", MEM + "/claude")
shutil.copytree(TOOLS, KIT)
for name, old in (("codegraph-rules.md", "`drsg-watch` MCP tools"), ("superpowers-docs.md", "写这些归档文件用 Write/Edit")):
    template = get(KIT + "/templates/" + name)
    put(KIT + "/templates/" + name, template.replace(old, "x"))
    out = run("on", P, tools=KIT)
    check("N1 %s: nothing written" % name, [out[0], "%s has 0 of" % name in out[1], get(MD), get(HOME + "/.codex/hooks.json")], [1, True, None, None])
    put(KIT + "/templates/" + name, template)
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
