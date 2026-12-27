#!/usr/bin/env bash
# The shell function `codex` (codex-shell.sh, codex_launch.py) with a stand-in
# codex that prints what it was started with. The last line is "PASS n/n".
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import json, os, pty, shutil, subprocess, sys

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
P, OTHER, HOME, MEM = T + "/proj", T + "/other", T + "/home", T + "/mem"
OPEN = "接待办（由 kit 自动发送）"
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


put(T + "/bin/codex", """#!/bin/sh
IGNORED=$(sed -n "s/^SigIgn:[[:space:]]*//p" /proc/$$/status) exec "%s" "%s/codex.py" "$@"
""" % (sys.executable, T), 0o755)
put(T + "/codex.py", """import json, os, sys
print(json.dumps({"args": sys.argv[1:], "lanes": os.environ.get("DRSG_EVENT_LANES"), "claude": os.environ.get("CLAUDECODE"),
                  "parent": os.getppid(), "ignored": os.environ["IGNORED"]}))
sys.exit(7)
""")
ENV = {"PATH": T + "/bin:" + os.environ["PATH"], "HOME": HOME, "DRSG_MEM_DIR": MEM, "PYTHONDONTWRITEBYTECODE": "1"}
put(P + "/.drsg/env", "")
os.makedirs(P + "/sub")
put(OTHER + "/.drsg/env", "")
put(OTHER + "/.drsg/lanes", "alpha\n")
subprocess.run([sys.executable, TOOLS + "/codex_config.py", "on", P], env=ENV, check=True, stdout=subprocess.DEVNULL)
UNTRUSTED = open(HOME + "/.codex/config.toml").read()
TRUSTED = UNTRUSTED + "".join('\n[hooks.state."%s/.codex/hooks.json:%s:0:0"]\ntrusted_hash = "sha256:x"\n' % (HOME, event)
                              for event in ("session_start", "user_prompt_submit"))
put(HOME + "/.codex/config.toml", TRUSTED)


def start(*args, cwd=P, typed="", tools=TOOLS, before="", tty="1", **env):
    """(what codex got, exit code, stderr); all None when it did not start, `parent` True when nothing is in between."""
    done = subprocess.run(["bash", "-c", '%s. "$1/codex-shell.sh"; shift\ncodex "$@"; rc=$?; echo "$$"; exit $rc' % before, "_", tools, *args],
                          input=typed, text=True, capture_output=True, cwd=cwd, env=dict(ENV, CODEX_PICK_FORCE_TTY=tty, **env))
    out = done.stdout.splitlines()
    got = json.loads(out[0]) if len(out) > 1 else dict.fromkeys(("args", "lanes", "claude", "parent", "ignored"))
    if len(out) > 1:
        got["parent"] = got["parent"] == int(out[-1])
    return got, done.returncode, done.stderr


def args(*typed, **more):
    return start(*typed, **more)[0]["args"]


got, code, said = start()
check("L1 a plain start", [got["args"], code, said], [["--no-daemon", OPEN], 7, ""])
check("L1 codex is a direct child of the shell", got["parent"], True)
check("L1 with the default signals", int(got["ignored"] or "-1", 16) & (1 << 12 | 1 << 24), 0)
check("L1 in a subdirectory", args(cwd=P + "/sub"), ["--no-daemon", OPEN])
check("L1 --no-daemon is not doubled", args("--no-daemon"), ["--no-daemon", OPEN])
check("L1 without a terminal: as typed", args(tty="0"), [])
main, side = pty.openpty()
shell = subprocess.Popen(["bash", "-c", '. "$1/codex-shell.sh"; codex', "_", TOOLS], cwd=P, env=ENV, stdin=side, stdout=side, stderr=side)
shell.wait()
seen = os.read(main, 4096).decode()
check("L1 on a real terminal", '"args": ["--no-daemon"' in seen, True)

for typed, opening in (
        (["-m", "gpt", "--search"], True), (["-mgpt", "-c", "a=b"], True), (["--sandbox=read-only"], True),
        (["hello"], False), (["-m", "gpt", "hello"], False), (["--", "exec"], False), (["-i", "a.png"], False),
        (["resume"], False), (["resume", "--last"], True), (["resume", "ID"], True), (["-m", "gpt", "resume", "ID"], True),
        (["resume", "ID", "hello"], False), (["resume", "--last", "hello"], False), (["fork", "--last"], True), (["fork"], False)):
    check("L2 " + " ".join(typed), args(*typed), ["--no-daemon"] + typed + [OPEN] * opening)
for typed in (["exec", "hi"], ["e", "hi"], ["-m", "gpt", "exec", "hi"], ["review"], ["mcp", "list"], ["agents"], ["app-server"],
              ["--help"], ["resume", "--help"], ["-V"], ["--worktree"], ["--cloud"], ["--remote", "ws://h:1"]):
    check("L3 as typed: " + " ".join(typed), args(*typed), typed)
check("L3 as typed in another project, without its menu", [args(cwd=OTHER), args(cwd=OTHER, typed="1\n")], [[], []])
check("L3 -C decides which project it is", [args("-C", P, cwd=OTHER), args("-C", OTHER)],
      [["--no-daemon", "-C", P, OPEN], ["-C", OTHER]])

put(HOME + "/.codex/config.toml", UNTRUSTED)
got, code, said = start()
check("L4 hooks not trusted: no opening line", [got["args"], said],
      [["--no-daemon"], "Codex hooks are not trusted yet: trust them when Codex asks, then send a first message.\n"])
check("L4 unless this start runs them anyway", args("--dangerously-bypass-hook-trust"),
      ["--no-daemon", "--dangerously-bypass-hook-trust", OPEN])
put(HOME + "/.codex/config.toml", TRUSTED)

put(P + "/.drsg/lanes", "alpha\nbeta\n")
got, code, said = start(typed="2\n")
check("L5 the lane menu", [got["lanes"], got["args"], said.splitlines()[:3]],
      ["beta", ["--no-daemon", OPEN], ["Event lane for this session (Enter = default lane, Ctrl+C = cancel):",
                                       "  1) alpha（空闲可用）", "  2) beta（空闲可用）"]])
check("L5 also from a subdirectory", start(typed="1,2\n", cwd=P + "/sub")[0]["lanes"], "alpha,beta")
check("L5 Enter: the default lane", start(typed="\n")[0]["lanes"], None)
got, code, said = start()
check("L5 the end of input starts nothing", [got["args"], code], [None, 130])
check("L5 no menu for codex exec", start("exec", "hi")[2], "")
got, code, said = start(DRSG_EVENT_LANES="mine")
check("L6 a lane set by hand: no menu", [got["lanes"], said], ["mine", ""])
got, code, said = start(CODEX_PICK_LANES="0")
check("L6 the menu turned off", [got["lanes"], got["args"], said], [None, ["--no-daemon", OPEN], ""])
got, code, said = start(typed="1\n", DRSG_EVENT_LANES="outer", CLAUDECODE="1")
check("L6 a lane inherited from Claude Code", [got["lanes"], got["claude"], said.splitlines()[0]],
      ["alpha", None, "Ignoring DRSG_EVENT_LANES=outer inherited from a Claude session (CLAUDECODE is set); "
                      "unset CLAUDECODE to pin a lane by hand."])
put(P + "/.drsg/lanes", "a b\n")
got, code, said = start()
check("L7 a broken lane file starts nothing", [got["args"], code, said],
      [None, 1, "ERROR: lane picker failed (invalid lane name on %s/.drsg/lanes:1); Codex was not started. "
                "Set CODEX_PICK_LANES=0 to bypass.\n" % P])
os.unlink(P + "/.drsg/lanes")

shutil.copytree(TOOLS, T + "/tools", ignore=shutil.ignore_patterns("__pycache__"))
put(T + "/tools/codex_project.py", "def find(directory):\n    raise OSError('gone')\n")
got, code, said = start("resume", tools=T + "/tools", CLAUDECODE="1")
check("L8 a failure of ours: as typed", [got["args"], got["claude"], said],
      [["resume"], "1", "drsg: starting codex as typed (OSError: gone)\n"])
if os.path.exists(T + "/tools/codex_launch.py"):
    os.unlink(T + "/tools/codex_launch.py")
check("L8 without the launcher: as typed", args("resume", tools=T + "/tools"), ["resume"])
check("L8 next to an alias of the user's", args(before="shopt -s expand_aliases; alias codex='codex --search'\n"),
      ["--no-daemon", "--search", OPEN])
check("L8 without codex", start(PATH=os.path.dirname(sys.executable) + ":/usr/bin:/bin")[1:], (127, "codex: command not found\n"))
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
