#!/usr/bin/env bash
# The shell function `agy` (agy-shell.sh, agy_launch.py) with a stand-in agy that prints
# what it was started with, and the status line. The last line is "PASS n/n".
set -u
unset AGY_CLI_AUTO_COMPACT_OVERRIDE CLAUDE_CONFIG_DIR DRSG_MEM_DIR DRSG_EVENT_LANES CLAUDECODE DRSG_HARNESS EVENT_POLL_OWNER_PID AGY_PICK_LANES
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import json, os, shutil, subprocess, sys

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
P, OTHER, HOME, MEM = T + "/proj", T + "/other", T + "/home", T + "/mem"
total = good = 0


def check(name, got, want):
    global total, good
    total += 1
    good += got == want
    print("ok   " + name if got == want else "FAIL %s: got %r want %r" % (name, got, want))


def put(path, text, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as stream:
        stream.write(text)
    os.chmod(path, mode)


put(T + "/bin/agy", """#!/bin/sh
IGNORED=$(sed -n "s/^SigIgn:[[:space:]]*//p" /proc/$$/status) exec "%s" "%s/agy.py" "$@"
""" % (sys.executable, T), 0o755)
put(T + "/agy.py", """import json, os, sys
print(json.dumps({"args": sys.argv[1:], "compact": os.environ.get("AGY_CLI_AUTO_COMPACT_OVERRIDE"), "lanes": os.environ.get("DRSG_EVENT_LANES"), "claude": os.environ.get("CLAUDECODE"),
                  "parent": os.getppid(), "ignored": os.environ["IGNORED"]}))
sys.exit(7)
""")
ENV = {"PATH": T + "/bin:" + os.environ["PATH"], "HOME": HOME, "DRSG_MEM_DIR": MEM, "PYTHONDONTWRITEBYTECODE": "1"}
SAVED = HOME + "/.gemini/antigravity-cli/settings.json"
put(SAVED, '{"theme": "x"}')
put(MEM + "/antigravity.json", json.dumps({"projects": [P]}))
os.makedirs(P + "/sub")
put(OTHER + "/.drsg/lanes", "alpha\n")
STATUS = {"statusLine": {"type": "command", "command": "python3 %s/agy_session.py" % TOOLS, "stack_with_default": True}}
def drawing(what):
    return {"statusLine": dict(STATUS["statusLine"], command=STATUS["statusLine"]["command"] + what)}


LINE = json.dumps(dict(drawing(" context quota"), usageIndicators=[]))
OWN, OPEN = ["--no-server"], ["-i", "kit-opening"]
SHOWN = ["--settings", LINE]


def start(*args, cwd=P, typed="", tools=TOOLS, before="", tty="1", **env):
    """(what agy got, exit code, stderr); all None when it did not start, `parent` True when nothing is in between."""
    done = subprocess.run(["bash", "-c", '%s. "$1/agy-shell.sh"; shift\nagy "$@"; rc=$?; echo "$$"; exit $rc' % before, "_", tools, *args],
                          input=typed, text=True, capture_output=True, cwd=cwd, env=dict(ENV, AGY_PICK_FORCE_TTY=tty, **env))
    out = done.stdout.splitlines()
    got = json.loads(out[0]) if len(out) > 1 else dict.fromkeys(("args", "compact", "lanes", "claude", "parent", "ignored"))
    if len(out) > 1:
        got["parent"] = got["parent"] == int(out[-1])
    return got, done.returncode, done.stderr


def args(*typed, **more):
    return start(*typed, **more)[0]["args"]


got, code, said = start()
check("L1 a plain start", [got["args"], code, said], [OWN + SHOWN + OPEN, 7, ""])
check("L1 agy is a direct child of the shell, with the default signals", [got["parent"], int(got["ignored"] or "-1", 16) & (1 << 12 | 1 << 24)], [True, 0])
check("L1 in a subdirectory", args(cwd=P + "/sub"), OWN + SHOWN + OPEN)
check("L1 without a terminal: as typed", args(tty="0"), [])
for typed, own, line, opening in (
        (["--no-server"], [], SHOWN, OPEN), (["-c"], OWN, SHOWN, OPEN), (["-r", "ID"], OWN, SHOWN, OPEN), (["--conversation=ID"], OWN, SHOWN, OPEN),
        (["--model", "Gemini Hydrogen (Low)", "--mode=auto"], OWN, SHOWN, OPEN), (["--dangerously-skip-permissions"], OWN, SHOWN, OPEN),
        (["-i", "hello"], OWN, SHOWN, []), (["--prompt-interactive=hello"], OWN, SHOWN, []), (["--settings", "{}"], OWN, [], OPEN)):
    check("L2 " + " ".join(typed), args(*typed), own + line + typed + opening)
for typed in (["-p", "hi"], ["--print=hi"], ["--model", "m", "-p", "hi"], ["--prompt", "hi"], ["mcp", "list"], ["--add-dir", "x", "server", "start"], ["update"],
              ["--help"], ["-h"], ["--version"], ["--hub"], ["--server"], ["--remote-agent"]):
    check("L3 as typed: " + " ".join(typed), args(*typed), typed)
check("L3 as typed in another project, without its menu", [args(cwd=OTHER), args(cwd=OTHER, typed="1\n")], [[], []])
put(SAVED, '{"statusLine": {"command": "mine"}}')
check("L4 the user's own status line stays", args(), OWN + OPEN)
put(SAVED, '{"usageIndicators": []}')
check("L4 the user's own choice of usage indicators stays", args(), OWN + ["--settings", json.dumps(STATUS)] + OPEN)
for chosen, what in ((["quota"], " quota"), (["context"], " context"), (["quota", "context"], " context quota")):
    put(SAVED, json.dumps({"usageIndicators": chosen}))
    check("L4 ours follow that choice: " + what, args(), OWN + ["--settings", json.dumps(drawing(what))] + OPEN)
put(SAVED, "// not JSON")
check("L4 settings nobody can read: no status line of ours", args(), OWN + OPEN)
os.unlink(SAVED)
check("L4 no settings yet", args(), OWN + SHOWN + OPEN)

put(P + "/.drsg/lanes", "alpha\nbeta\n")
got, code, said = start(typed="2\n")
check("L5 the lane menu", [got["lanes"], got["args"], said.splitlines()[:3]],
      ["beta", OWN + SHOWN + OPEN, ["Event lane for this session (Enter = default lane, Ctrl+C = cancel):", "  1) alpha（空闲可用）", "  2) beta（空闲可用）"]])
got, code, said = start()
check("L5 the end of input starts nothing", [got["args"], code], [None, 130])
check("L5 no menu for agy -p", start("-p", "hi")[2], "")
got, code, said = start(DRSG_EVENT_LANES="mine")
check("L6 a lane set by hand: no menu", [got["lanes"], said], ["mine", ""])
got, code, said = start(AGY_PICK_LANES="0")
check("L6 the menu turned off", [got["lanes"], got["args"], said], [None, OWN + SHOWN + OPEN, ""])
got, code, said = start(typed="1\n", DRSG_EVENT_LANES="outer", CLAUDECODE="1")
check("L6 a lane inherited from Claude Code", [got["lanes"], got["claude"], said.splitlines()[0]],
      ["alpha", None, "Ignoring DRSG_EVENT_LANES=outer inherited from a Claude session (CLAUDECODE is set); unset CLAUDECODE to pin a lane by hand."])
put(P + "/.drsg/lanes", "a b\n")
got, code, said = start()
check("L7 a broken lane file starts nothing", [got["args"], code, said],
      [None, 1, "ERROR: lane picker failed (invalid lane name on %s/.drsg/lanes:1); agy was not started. Set AGY_PICK_LANES=0 to bypass.\n" % P])
os.unlink(P + "/.drsg/lanes")

SIZE = P + "/.drsg/agy-compact"
check("L11 no size given: agy's own", start()[0]["compact"], None)
put(SIZE, "300000\n")
check("L11 the size the project names", [start(*typed, cwd=where, tty=tty)[0]["compact"] for typed, where, tty in (
    ((), P, "1"), (("-c",), P + "/sub", "1"), (("-p", "hi"), P, "0"), (("--print=hi",), P, "1"), (("--model", "m"), P, "0"))], ["300000"] * 5)
check("L11 nothing else changes for agy -p", args("-p", "hi"), ["-p", "hi"])
check("L11 not for what may serve other projects", [start(*typed)[0]["compact"] for typed in (["server", "start"], ["mcp", "list"], ["--hub"], ["--server"], ["--remote-agent"])], [None] * 5)
check("L11 a variable set by hand wins", [start(AGY_CLI_AUTO_COMPACT_OVERRIDE=own)[0]["compact"] for own in ("80%", "")], ["80%", ""])
put(OTHER + "/.drsg/agy-compact", "300000\n")
got, code, said = start(cwd=OTHER)
check("L11 not in a project without the kit", [got["compact"], said], [None, ""])
for size in ("50000", "300K", "300k"):
    put(SIZE, size)
    got, code, said = start()
    check("L11 as written: " + size, [got["compact"], said], [size, ""])
for size in ("49999", "49K", "0", "", "300,000", "50%", "0.3M", "300000\n200000", "-300000", "٣٠٠٠٠٠"):
    put(SIZE, size)
    got, code, said = start("-p", "hi", tty="0")
    check("L11 not used, and said: " + ascii(size), [got["compact"], got["args"], said],
          [None, ["-p", "hi"], "drsg: %s is not used: write one number of tokens, at least 50000, such as 300000 or 300K\n" % SIZE])
os.unlink(SIZE)
os.mkdir(SIZE)
got, code, said = start()
check("L11 a file nobody can read: the rest as usual", [got["args"], got["compact"], said.partition(" is not used")[0]], [OWN + SHOWN + OPEN, None, "drsg: " + SIZE])
os.rmdir(SIZE)

shutil.copytree(TOOLS, T + "/tools", ignore=shutil.ignore_patterns("__pycache__"))
put(T + "/tools/codex_project.py", "def find(directory, agent):\n    raise OSError('gone')\n")
got, code, said = start("-c", tools=T + "/tools", CLAUDECODE="1")
check("L8 a failure of ours: as typed", [got["args"], got["claude"], said], [["-c"], "1", "drsg: starting agy as typed (OSError: gone)\n"])
if os.path.exists(T + "/tools/agy_launch.py"):
    os.unlink(T + "/tools/agy_launch.py")
check("L8 without the launcher: as typed", args("-c", tools=T + "/tools"), ["-c"])
check("L8 next to an alias of the user's", args(before="shopt -s expand_aliases; alias agy='agy --sandbox'\n"), OWN + SHOWN + ["--sandbox"] + OPEN)
check("L8 without agy", start(PATH=os.path.dirname(sys.executable) + ":/usr/bin:/bin")[1:], (127, "agy: command not found\n"))


def line(*flags, cwd=P, text=None, **env):
    """The status line of a window started with these arguments."""
    code = "import subprocess, sys; sys.stdout.write(subprocess.run([%r, %r], input=%r, text=True, capture_output=True).stdout)" % (
        sys.executable, TOOLS + "/agy_session.py", text or json.dumps({"cwd": cwd, "conversation_id": ""}))
    return subprocess.run(["agy", "-c", code, *flags], executable=sys.executable, text=True, capture_output=True, env=dict(ENV, **env)).stdout


check("L9 the status line names the lanes", [line("--no-server"), line("--no-server", DRSG_EVENT_LANES="a,b"), line("--no-server", DRSG_EVENT_LANES="a", CLAUDECODE="1")],
      ["proj · lane:default\n", "proj · lane:a,b\n", "proj · lane:default\n"])
check("L9 it begins with the directory agy is in", [line("--no-server", cwd=P + "/sub"), line("--no-server", cwd="/")], ["sub · lane:default\n", "\n"])


def quotas(quota, using="gemini-5h", cwd=P):
    """The status line with the quotas, for what agy says about them."""
    state = {"cwd": cwd, "model": using and {"quota_bucket": using}, "quota": quota}
    under = "import subprocess, sys; subprocess.run(sys.argv[1:])"   # an agy of its own, whatever the tests themselves run in
    return subprocess.run(["agy", "-c", under, sys.executable, TOOLS + "/agy_session.py", "quota"], executable=sys.executable,
                          input=json.dumps(state), text=True, capture_output=True, env=ENV).stdout


def left(hours, week):
    """What agy says: (fraction, seconds) of both quotas, and those of another group of models."""
    said = {"gemini-5h": hours, "gemini-weekly": week, "other-5h": (0.5, 9), "other-weekly": (0.5, 9)}
    return {name: {"remaining_fraction": pair[0], "reset_in_seconds": pair[1]} for name, pair in said.items() if pair}


HOURS, WEEK = (0.9898667, 15854), (0.7822505, 517949)
BOTH = "5小时剩 99%(4h) · 周剩 78%(5d)\n"
check("L10 both quotas next to the lane, whichever has less left",
      [quotas(left(HOURS, WEEK), using="gemini-weekly"), quotas(left(HOURS, WEEK)), quotas(left((0.24, 7637), (1, 604800)))],
      ["proj · lane:只读 · " + BOTH, "proj · lane:只读 · " + BOTH, "proj · lane:只读 · 5小时剩 24%(2h) · 周剩 100%(7d)\n"])
check("L10 the time until the reset", [quotas(left((0, 3599), (0.5, 86400))), quotas(left((1, 3600), (0.5, 86399)))],
      ["proj · lane:只读 · 5小时剩 0%(59m) · 周剩 50%(1d)\n", "proj · lane:只读 · 5小时剩 100%(1h) · 周剩 50%(23h)\n"])
check("L10 only one of them", [quotas(left(HOURS, None)), quotas(left(None, WEEK)), quotas(left((None, 9), WEEK))],
      ["proj · lane:只读 · 5小时剩 99%(4h)\n"] + ["proj · lane:只读 · 周剩 78%(5d)\n"] * 2)
check("L10 only the lane without them", [quotas(None), quotas({}), quotas(left(HOURS, WEEK), using=None), quotas(left(("x", 9), WEEK)), quotas([1])], ["proj · lane:只读\n"] * 5)
check("L10 only when asked", line(text=json.dumps({"cwd": P, "model": {"quota_bucket": "gemini-5h"}, "quota": left(HOURS, WEEK)})), "proj · lane:只读\n")
check("L10 without a lane", quotas(left(HOURS, WEEK), cwd=OTHER), "other · " + BOTH)


def used(window, *what, **more):
    """The status line with the context, for what agy says about it."""
    state = dict({"cwd": P, "context_window": window}, **more)
    under = "import subprocess, sys; subprocess.run(sys.argv[1:])"
    return subprocess.run(["agy", "-c", under, sys.executable, TOOLS + "/agy_session.py", *(what or ("context",))], executable=sys.executable,
                          input=json.dumps(state), text=True, capture_output=True, env=ENV).stdout


def window(tokens, percent, size=1048576):
    return {"total_input_tokens": tokens, "total_output_tokens": 103, "context_window_size": size, "used_percentage": percent}


check("L12 the context used, of the size it is compacted at", [used(window(170128, 56.70933333333333)), used(window(170128, 56.70933333333333, 300000)), used(window(31572, 52.62))],
      ["proj · lane:只读 · 上下文 57% (170k/300k)\n"] * 2 + ["proj · lane:只读 · 上下文 53% (32k/60k)\n"])
check("L12 in millions", [used(window(524288, 50)), used(window(999600, 95.33)), used(window(499750, 50))],
      ["proj · lane:只读 · 上下文 %s\n" % text for text in ("50% (524k/1.0M)", "95% (1.0M/1.0M)", "50% (500k/1.0M)")])
check("L12 nothing used yet", used(window(0, 0, 0)), "proj · lane:只读 · 上下文 0%\n")
check("L12 not known", [used(None), used({}), used([1]), used(window("x", 9))], ["proj · lane:只读\n"] * 4)
check("L12 only when asked", used(window(1000, 1), "quota"), "proj · lane:只读\n")
check("L12 before the quotas", used(window(200000, 50), "quota", "context", model={"quota_bucket": "gemini-5h"}, quota=left(HOURS, WEEK)),
      "proj · lane:只读 · 上下文 50% (200k/400k) · " + BOTH)
check("L9 read-only, elsewhere, not understood", [line(), line("--no-server", cwd=OTHER), line("--no-server", text="x")], ["proj · lane:只读\n", "other\n", "lane:?\n"])
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
