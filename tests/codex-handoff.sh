#!/usr/bin/env bash
# The handoff after a compaction in Codex: codex_transcript.py, codex_handoff.py and
# the delivery by the start hook. Sessions are bash processes named codex or claude;
# there is no memory daemon. The last line is "PASS n/n".
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
unset DRSG_COMPACT_HANDOFF DRSG_COMPACT_HANDOFF_TTL_HOURS EVENT_POLL_OWNER_PID DRSG_HARNESS
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import glob, json, os, subprocess, sys, time

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
sys.path.insert(0, TOOLS)
total = good = 0
sessions = []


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


# Rows in the form codex 0.180.0 writes
def item(kind, **fields):
    return {"timestamp": "t", "type": "event_msg", "payload": {"type": "item_completed", "item": dict({"type": kind, "id": "i"}, **fields)}}


def said(text):
    return item("UserMessage", content=[{"type": "text", "text": text, "text_elements": []}])


def answer(text):
    return item("AgentMessage", content=[{"type": "Text", "text": text}], phase="final")


def ran(command, output="", code=0, **fields):
    return item("CommandExecution", **dict({"command": ["/bin/bash", "-lc", command], "parsed_cmd": [], "source": "unified_exec_startup",
                "status": "failed" if code else "completed", "aggregated_output": output, "exit_code": code}, **fields))


def mcp(output, error=False, **arguments):
    return item("McpToolCall", server="srv", tool="do", arguments=arguments, status="failed" if error else "completed",
                result={"content": [{"type": "text", "text": output}], "isError": error})


def plan(*steps):
    return {"timestamp": "t", "type": "response_item", "payload": {"type": "function_call", "name": "update_plan", "call_id": "p",
            "arguments": json.dumps({"plan": [{"step": step, "status": status} for step, status in steps]})}}


def record(name, *rows, tail=""):
    with open(T + "/" + name, "w") as stream:
        stream.write("".join(json.dumps(row, ensure_ascii=False) + "\n" for row in rows) + tail)
    return T + "/" + name


def converted(*rows, **options):
    """(name, input, output, failed) of each tool call, and other rows as (type, content)."""
    import codex_transcript
    out, used = [], {}
    for row in codex_transcript.rows(record("convert", *rows, tail='{"cut'), **options):
        content = row["message"]["content"]
        for block in content if isinstance(content, list) else [{"type": "text", "text": content}]:
            if block["type"] == "tool_use":
                used[block["id"]] = (block["name"], block["input"])
                if block["name"] == "TodoWrite":
                    out.append(used[block["id"]])
            elif block["type"] == "tool_result":
                out.append(used[block["tool_use_id"]] + (block["content"], block["is_error"]))
            else:
                out.append((row["type"] + "!" * bool(row.get("isCompactSummary")), block["text"]))
    return out


DECLINED = "The user doesn't want to proceed with this tool use."
check("C1 messages and commands", attempt(converted, said("hi"), answer("yes"), ran("ls", "a\n"), ran("false x", "bad", 1),
      ran("mine", source="user_shell"), ran("rm x", status="declined", exit_code=None),
      ran("cat a.md", parsed_cmd=[{"type": "read", "cmd": "cat a.md", "name": "a.md", "path": "/p/a.md"}])),
      [("user", "hi"), ("assistant", "yes"), ("Bash", {"command": "ls", "reads": []}, "a\n", False),
       ("Bash", {"command": "false x", "reads": []}, "bad", True), ("Bash", {"command": "rm x", "reads": []}, DECLINED, True),
       ("Bash", {"command": "cat a.md", "reads": ["/p/a.md"]}, "", False)])
check("C2 files and MCP calls", attempt(converted, item("FileChange", status="completed", stderr="", changes={
      "/p/new": {"type": "add"}, "/p/old": {"type": "update"}}), mcp("fine", key="k"), mcp("broken", error=True)),
      [("Write", {"file_path": "/p/new"}, "", False), ("Edit", {"file_path": "/p/old"}, "", False),
       ("mcp__srv__do", {"key": "k"}, "fine", False), ("mcp__srv__do", {}, "broken", True)])
check("C3 the plan", attempt(converted, plan(("one", "completed"), ("二", "in_progress"))),
      [("TodoWrite", {"todos": [{"content": "one", "status": "completed"}, {"content": "二", "status": "in_progress"}]})])
LEAD = "Another language model started to solve this problem and produced a summary. Use it to assist with your own analysis:\n"
check("C4 a summary that is readable, and one that is not", attempt(converted, {"type": "compacted", "payload": {"message": LEAD + "SUM"}},
      {"type": "compacted", "payload": {"message": ""}}), [("user!", "SUM")])
check("C5 rows it does not know", attempt(converted, {"type": "event_msg", "payload": None}, {"type": "new"}, ["x"], item("Reasoning"),
      item("CommandExecution", command=None, parsed_cmd=5), said("after")), [("user", "after")])
check("C6 only the end of a long record", attempt(lambda: converted(said("first"), said("x" * 500), said("last"), tail=400)), [("user", "last")])

# The handoff itself
P, MEM = T + "/proj", T + "/mem"
for path in (P + "/.drsg", MEM, T + "/home"):
    os.makedirs(path)
open(P + "/.drsg/env", "w").close()
json.dump({"projects": [P]}, open(MEM + "/codex.json", "w"))
ENV = {"PATH": os.environ["PATH"], "HOME": T + "/home", "DRSG_MEM_DIR": MEM, "PYTHONDONTWRITEBYTECODE": "1", "DRSG_API": "http://127.0.0.1:9/rpc"}


def git(*args):
    return subprocess.run(["git", "-C", P, *args], env=ENV, text=True, capture_output=True).stdout.strip()


git("init", "-q", "-b", "main")
open(P + "/.gitignore", "w").write(".drsg\n")
git("add", ".")
git("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "start")
open(P + "/changed.txt", "w").write("x")
HEAD = git("rev-parse", "HEAD")
KEY = "sk-" + "a1B2c3D4" * 6
FULL = [said("【待办轮询】本项目有新的待办"), said("接待办（由 kit 自动发送）"), said("## 交接\n1. first rule"), answer("early"),
        ran("cat x", parsed_cmd=[{"type": "read", "path": path} for path in ("/p/plan.md", "/p/AGENTS.md", "/h/.codex/drsg/R.md", "/p/x.py", "/p/plan.md")]),
        item("FileChange", status="completed", changes={"/p/design.md": {"type": "update"}}),
        ran("make a", "old error", 2), ran("make a"), ran("grep none", "", 1), ran("rm x", status="declined", exit_code=None),
        ran("make b", "x" * 500 + "\nlast line", 2), mcp("no such key", error=True, key="k"),
        plan(("one", "completed"), ("two", "in_progress"), ("three", "pending")),
        said("y" * 590 + " " + KEY), answer("before last"), answer("- done\n## Pending Tasks")]
WANT = """## 交接
由 kit 从会话记录整理，不是模型写的总结：只有事实，没有判断的理由。先用 git status 和 git log 核实。
- 计划、判据、设计文档的路径 [handoff:docs]：本会话读过或改过的文档，最近的在后
  - /p/plan.md
  - /p/design.md
- 当前分支，起点 tree 或起点提交 [handoff:origin]：main，压缩时的 HEAD 是 %s
- 做到计划的第几步，这一步完成到哪 [handoff:progress]：
  - 已完成：one
  - 进行中：two
  - 未开始：three
- 下一步要做的第一件事 [handoff:next]：two
- 未解决的报错 [handoff:errors]：之后没有再成功过的，最近的在后
  > make b
  > …（前面省略）%s
  > last line
  > mcp__srv__do {"key": "k"}
  > no such key
- 用户的口头约束 [handoff:constraints]：没有单独整理，用户原话见下面 All user messages
- 改过但还没提交的文件清单 [handoff:files]：见上面 S1 头部的“改动路径”

## All user messages（最近的在后，逐字）
> ## 交接
> 1. first rule

> %s

## Current Work（最后两条回复，最近的在后）
> before last

> - done
> ## Pending Tasks

## Pending Tasks
见上面的计划列表和 S1 头部的未关闭 Event。

## Optional Next Step
见上面的“下一步要做的第一件事”。"""


def summarize(*rows):
    import codex_handoff, codex_transcript
    return codex_handoff.summarize(codex_transcript.rows(record("summary", *rows)), "main", HEAD)


def tidy(text):
    while "\n\n\n" in text:
        text = text.replace("\n\n\n", "\n\n")
    return text


full = attempt(summarize, *FULL)
masked = [line for line in full.splitlines() if line.startswith("> yyy")]
check("H1 every field, line by line", tidy(full), WANT % (HEAD, "x" * 390, masked[0][2:] if masked else "?"))
check("H1 a secret at the cut is masked first", ["sk-a" in full, len(masked)], [False, 1])
check("H2 nothing to report", [line for line in attempt(summarize).splitlines() if "无" in line or "Current Work" in line], [
      "- 计划、判据、设计文档的路径 [handoff:docs]：无",
      "- 做到计划的第几步，这一步完成到哪 [handoff:progress]：没有计划列表，见下面 Current Work",
      "- 下一步要做的第一件事 [handoff:next]：见下面 Current Work", "- 未解决的报错 [handoff:errors]：无",
      "无", "## Current Work（最后两条回复，最近的在后）", "无"])
many = attempt(summarize, *[said("%d " % i + "z" * 590) for i in range(9)], {"type": "compacted", "payload": {"message": LEAD + "## 交接\nSUM"}})
check("H3 the latest messages when there are many", [line[:4] for line in many.splitlines() if "zzz" in line], ["> 5 ", "> 6 ", "> 7 ", "> 8 "])
check("H3 a readable summary, quoted", many.partition("模型自己写的压缩摘要：\n")[2].splitlines()[:2], ["> ## 交接", "> SUM"])


# Saving and delivery
class Session:
    """A process named `name`; hooks run as its children."""

    def __init__(self, name, *args, **env):
        self.shell = subprocess.Popen([name, T + "/session.sh", *args], executable="/bin/bash", text=True, cwd=P,
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=dict(ENV, **env))
        self.name = name
        sessions.append(self)

    def hook(self, event, sid, **payload):
        json.dump(dict({"session_id": sid, "hook_event_name": event, "cwd": P}, **payload), open(T + "/stdin", "w"))
        script = "codex-hook.py %s" % event if self.name == "codex" else "templates/hooks/%s.py" % (
            "session_start" if event == "SessionStart" else "compact_handoff")
        self.shell.stdin.write("CLAUDE_PROJECT_DIR=%s python3 %s/%s <%s/stdin 2>%s/stderr; echo; echo ::end\n" % (P, TOOLS, script, T, T))
        self.shell.stdin.flush()
        out = ""
        for line in self.shell.stdout:
            if line == "::end\n":
                return out.strip()
            out += line

    def compact(self, sid, path, **payload):
        return self.hook("PostCompact", sid, transcript_path=path, trigger="auto", **payload)

    def told(self, sid, source):
        """The handoff text a start hook gives, from its first line on."""
        out = json.loads(self.hook("SessionStart", sid, source=source) or "{}")
        text = out.get("hookSpecificOutput", {}).get("additionalContext", "")
        return text[text.index("历史压缩交接"):] if "历史压缩交接" in text else ""

    def kill(self):
        self.shell.kill()
        self.shell.wait()


def saved():
    return len(glob.glob(T + "/home/.local/share/drsg/compact-handoffs/*/*.json"))


def marks(session, sid, source="startup"):
    """Which of the users' words in the handoffs reach the session."""
    text = session.told(sid, source)
    return [word for word in ("ONE", "TWO", "THREE", "FOUR", "FIVE") if "> " + word in text]


open(T + "/session.sh", "w").write('while read -r line; do eval "$line"; done\n')
try:
    a = Session("codex", "--no-daemon")
    check("D1 the hook says nothing", a.compact("a1", record("one", said("ONE"), ran("nosuch", "not found", 127))), "")
    text = a.told("a1", "compact")
    check("D1 the same session gets it", [line for line in text.splitlines() if line in (
          "branch：main", "HEAD：" + HEAD, "- changed.txt", "> ONE", "  > nosuch", "  > not found")],
          ["branch：main", "HEAD：" + HEAD, "- changed.txt", "  > nosuch", "  > not found", "> ONE"])
    check("D1 without a warning about missing parts", [word for word in ("缺少章节", "没有「交接」", "字段缺失") if word in text], [])
    check("D1 once", marks(a, "a1", "compact"), [])
    b = Session("codex", "--no-daemon")
    check("D2 not another session while this one runs", marks(b, "b1"), [])
    a.compact("a1", record("two", said("TWO")))
    check("D2 a second compaction, a new handoff", marks(a, "a1", "compact"), ["TWO"])
    a.kill()
    check("D2 left after it: the next session gets it", marks(b, "b2"), ["TWO"])
    check("D2 and only that one", marks(b, "b3"), [])
    b.compact("b3", record("three", said("THREE")))
    b.kill()
    lane = Session("codex", "--no-daemon", DRSG_EVENT_LANES="other")
    check("D3 not another lane", marks(lane, "l1"), [])
    lane.kill()
    claude = Session("claude")
    check("D3 Claude Code picks it up", marks(claude, "c1"), ["THREE"])
    claude.compact("c1", record("own", said("x")), compact_summary="## 交接\nWRITTEN BY THE MODEL")
    check("D3 its own handoff is saved", saved(), 3)
    check("D3 its own compactions are as before", claude.told("c1", "compact"), "")
    shared = Session("codex")
    shared.compact("s1", record("four", said("FOUR")))
    check("D4 a read-only session gets its own", marks(shared, "s1", "compact"), ["FOUR"])
    c = Session("codex", "--no-daemon")
    check("D4 the session that receives Events does not", marks(c, "d1"), [])
    c.compact("d1", record("five", said("FIVE")))
    c.kill()
    check("D4 the next read-only one does, and nothing else", marks(shared, "s2"), ["FOUR"])
    claude.kill()
    d = Session("codex", "--no-daemon")
    check("D4 which leaves the other for its lane", marks(d, "d2"), ["FIVE"])
    count = saved()
    for name, path, more in (("a sub-agent", record("sub", said("x")), {"agent_id": "x"}), ("no record", None, {}),
                             ("a record that is gone", T + "/gone", {})):
        check("D5 %s: nothing saved, nothing said" % name, [d.compact("n1", path, **more), saved() - count], ["", 0])
    off = Session("codex", "--no-daemon", DRSG_COMPACT_HANDOFF="0")
    check("D5 turned off", [off.compact("o1", record("off", said("x"))), saved() - count], ["", 0])
finally:
    for session in sessions:
        session.shell.kill()
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
