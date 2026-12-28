#!/usr/bin/env bash
# A dsh session's record as the rows of a Claude Code transcript, and the retrospective
# of it. The record is invented, in the form dsh 0.3.0-rc.5 writes; the expected numbers
# were counted by hand. The last line is "PASS n/n".
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
command -v node >/dev/null || { echo "SKIPPED: node is not installed, nothing was tested"; exit 1; }
unset DSH_HOME DRSG_MEM_DIR DRSG_HARNESS
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" RETRO="$HERE/../skills/agent-efficiency-retro" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import json, os, shutil, subprocess, sys

T, TOOLS, RETRO = os.environ["T"], os.environ["TOOLS"], os.environ["RETRO"]
sys.path.insert(0, TOOLS)
import dsh_transcript
total = good = 0


def check(name, got, want):
    global total, good
    total += 1
    good += got == want
    print("ok   " + name if got == want else "FAIL %s:\n  got  %r\n  want %r" % (name, got, want), flush=True)


def attempt(function, *args):
    try:
        return function(*args)
    except Exception as exc:
        return "%s: %s" % (type(exc).__name__, exc)


def event(second, kind, **data):
    return {"type": kind, "seq": 0, "time": (1798300000 + second) * 1000, "data": data}


def part(text):
    return [{"type": "reasoning", "text": "HIDDEN"}, {"type": "text", "text": text}]


def said(second, text, kind="user"):
    return event(second, "user/message", source={"kind": kind}, content=part(text))


def answer(second, key, text="", tokens=None):
    usage = {} if tokens is None else {"usage": dict(zip(("inputTokens", "cacheReadTokens", "outputTokens"), tokens), cacheWriteTokens=0)}
    return event(second, "assistant/message", message={"id": key, "content": part(text)}, stream=["x"], **usage)


def call(second, key, name, **given):
    return event(second, "tool/call", callId=key, name=name, arguments=json.dumps(given))


def result(second, key, text="ok", wrong=False):
    return event(second, "tool/result", message={"toolCallId": key, "isError": wrong, "content": part(text)})


P = T + "/proj"
# 6 calls in 4 of 5 replies, two of them with two.
WORK = [
    said(0, "do it"), said(0, "memory", "drsg-harness-kit"),
    answer(6, "r1", "on it", (50, 950, 50)), call(6, "c1", "bash", command="cat a.md"), call(6, "c2", "read", file_path="/p/a.md"), result(7, "c1"), result(8, "c2"),
    answer(14, "r2", "", (50, 1950, 60)), call(14, "c3", "bash", command="make all"), result(20, "c3", "make: x: No such file or directory\n[exit code: 2]"),
    answer(26, "r3", "", (50, 2950, 70)), call(26, "c4", "apply_patch", input="*** Begin Patch\n*** Update File: /p/b.py\n*** Add File: /p/c.py\n"), result(27, "c4"),
    call(27, "c5", "mcp__drsg-events__event_reply", summary="x"), result(28, "c5"),
    answer(34, "r4", "done", (50, 3950, 80)),
    said(634, "again"),
    answer(640, "r5", "", (50, 4950, 90)), call(640, "c6", "bash", command="git status"), result(641, "c6", 'Error: the user rejected tool "bash"', True),
    said(700, "Event", "drsg-harness-kit-wake"), event(701, "turn/end")]


def write(name, header, *events, cut=0, form="session.v4.jsonl.zstd"):
    """A session's file as dsh writes it: each batch is a frame of its own."""
    folder = T + "/home/.dsh/sessions/--x--/" + name
    os.makedirs(folder, exist_ok=True)
    lines = [json.dumps(dict({"type": "session", "id": name, "cwd": P}, **header)) + "\n"] + [json.dumps(each, ensure_ascii=False) + "\n" for each in events]
    packed = b"".join(subprocess.run(["node", "-e", "process.stdout.write(require('zlib').zstdCompressSync(require('fs').readFileSync(0)))"],
                                     input=text.encode(), stdout=subprocess.PIPE, check=True).stdout for text in (lines[0], "".join(lines[1:])))
    path = folder + "/" + form
    open(path, "wb").write(packed[:len(packed) - cut] if form.endswith("zstd") else "".join(lines).encode())
    return path


def blocks(rows, kind):
    return [block for row in rows if isinstance(row["message"]["content"], list) for block in row["message"]["content"] if block["type"] == kind]


main = write("a", {}, *WORK)
rows = attempt(lambda: list(dsh_transcript.read(main)))
check("R1 replies and their tokens", attempt(lambda: [[row["message"]["id"], row["message"]["usage"]] for row in rows if "usage" in row["message"]]),
      [["r%d" % n, {"input_tokens": 50, "cache_read_input_tokens": n * 1000 - 50, "output_tokens": 40 + n * 10}] for n in range(1, 6)])
check("R2 a call belongs to its reply and has Claude Code's name", attempt(lambda: [[row["message"]["id"], *[(block["name"], block["input"]) for block in blocks([row], "tool_use")]]
      for row in rows if blocks([row], "tool_use")]), [
    ["r1", ("Bash", {"command": "cat a.md"})], ["r1", ("Read", {"file_path": "/p/a.md"})], ["r2", ("Bash", {"command": "make all"})],
    ["r3", ("Edit", {"reads": ["/p/b.py", "/p/c.py"]})], ["r3", ("mcp__drsg-events__event_reply", {"summary": "x"})], ["r5", ("Bash", {"command": "git status"})]])
check("R3 a command that failed is an error, a refusal is told as Claude Code tells it", attempt(lambda: [[block["is_error"], block["content"][:28]] for block in blocks(rows, "tool_result")]),
      [[False, "ok"], [False, "ok"], [True, "make: x: No such file or dir"], [False, "ok"], [False, "ok"], [True, "The user doesn't want to pro"]])
check("R4 what the user typed is a text, a wake-up is not, the kit's texts are left out", attempt(lambda: [row["message"]["content"] for row in rows
      if row["type"] == "user" and not blocks([row], "tool_result")]), ["do it", "again", [{"type": "text", "text": "Event"}]])
check("R5 the time", attempt(lambda: rows[1]["timestamp"]), "2026-12-26T15:46:46+00:00")
fork = write("fork", {"isSeeded": True}, *WORK, event(800, "session/end-seed", inherited=True), said(801, "x"),
             answer(802, "f1", "", (1, 0, 1)), call(802, "f", "bash", command="ls"), result(803, "f"), event(804, "session/end-seed"), said(805, "y"))
check("R6 a fork's own part only", attempt(lambda: [row["message"]["content"] for row in dsh_transcript.read(fork) if isinstance(row["message"]["content"], str)]), ["x", "y"])
check("R7 a file whose last part is not complete", attempt(lambda: list(dsh_transcript.read(write("cut", {"cwd": T}, *WORK, cut=9)))[:1] in ([], rows[:1])), True)
write("sub", {"cwd": P + "/sub", "origin": "subagent"}, said(1, "x"), answer(2, "s", "", (1, 0, 1)), call(2, "s", "bash", command="ls"), result(3, "s"))
write("other", {"cwd": P + "-2"}, *WORK)
write("a", {}, said(1, "OLDER"), form="session.v3.jsonl")
check("R8 one file of each session, the newest form", attempt(lambda: (os.environ.update(HOME=T + "/home"), [path[len(T + "/home/.dsh/sessions/--x--/"):] for path in dsh_transcript.files()])[1]),
      [name + "/session.v4.jsonl.zstd" for name in ("a", "cut", "fork", "other", "sub")])
check("R9 a record that is not compressed", attempt(lambda: [row["message"]["content"] for row in dsh_transcript.read(T + "/home/.dsh/sessions/--x--/a/session.v3.jsonl")]), ["OLDER"])


# The retrospective
def retro(script, *args):
    done = subprocess.run([sys.executable, script, "--agent", "dsh", *args], text=True, capture_output=True,
                          env={"PATH": os.environ["PATH"], "HOME": T + "/home", "PYTHONDONTWRITEBYTECODE": "1"})
    return done.stdout + done.stderr


WANT = ["主会话 7 次，子代理 1 次，合计 8", "分布: Bash 5, Read 1, Edit 1, mcp__drsg-events__event_reply 1",
        "带工具的回复 6 次，其中一次发起多个调用的 2 次（33%）", "git 只读检查: {'status': 1}",
        "子代理调度调用 0 次；代码图调用 0 次；Event 调用 1 次", "1 次，合计 10 分", "1 次；前几条:", "   make all"]
text = retro(RETRO + "/retro.py", "--project", P)
check("T1 the numbers of one project", [line for line in text.splitlines() if line in WANT or "Traceback" in line], WANT)
check("T1 of these files", "主会话文件 2，子代理文件 1" in text, True)
os.makedirs(T + "/home/.drsg-memory")
shutil.copytree(TOOLS, T + "/home/.drsg-memory/tools", ignore=shutil.ignore_patterns("__pycache__"))
shutil.copytree(RETRO, T + "/home/.claude/skills/agent-efficiency-retro")
check("T2 the installed copy", retro(T + "/home/.claude/skills/agent-efficiency-retro/retro.py", "--project", P), text)
check("T3 a project without sessions", retro(RETRO + "/retro.py", "--project", T + "/none"), "没有匹配的 transcript：dsh 会话，项目 %s/none\n" % T)
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
