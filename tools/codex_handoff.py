#!/usr/bin/env python3
"""After a compaction in Codex or Antigravity: save a handoff made from the session record.

Codex shows a hook neither the summary (OpenAI's own is encrypted) nor a way to
ask for one, and agy has no hook for it, so the facts are collected here. No model is called. The result has
the sections of a Claude Code summary, and compact_handoff.py stores and
delivers it like one: a session of either agent can pick it up.
"""
import importlib
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "templates", "hooks"))

import codex_launch
import codex_transcript
import compact_handoff

MADE = "由 kit 从会话记录整理，不是模型写的总结：只有事实，没有判断的理由。先用 git status 和 git log 核实。"
WAKE = "【待办轮询】"
RULES = ("AGENTS.md", "CLAUDE.md", "SKILL.md")
STATUS = {"completed": "已完成", "in_progress": "进行中", "pending": "未开始"}


def clip(text, size, end=False):
    """`text` without secrets, at most `size` characters: its start, or its end."""
    text = compact_handoff.redact(text.strip())[0]
    if len(text) <= size:
        return text
    return "…（前面省略）" + text[-size:] if end else text[:size] + "…（后面省略）"


def quoted(text, indent=""):
    """Never read as a heading or a field of the handoff itself."""
    return "\n".join((indent + "> " + line).rstrip() for line in text.splitlines())


def collect(rows):
    said, answers, documents, failed, calls, steps, summary = [], [], {}, {}, {}, [], ""
    for row in rows:
        content = row["message"]["content"]
        if row.get("isCompactSummary"):
            summary = content
        elif isinstance(content, str):
            if content.strip() and not content.startswith(WAKE) and content != codex_launch.OPENING:
                said.append(content)
        for block in content if isinstance(content, list) else ():
            if block["type"] == "text" and block["text"].strip():
                if row["type"] == "assistant":
                    answers.append(block["text"])
            elif block["type"] == "tool_use" and block["name"] == "TodoWrite":
                steps = block["input"]["todos"]
            elif block["type"] == "tool_use":
                calls[block["id"]] = block
                paths = block["input"].get("reads") if block["name"] == "Bash" else [block["input"].get("file_path")]
                for path in paths or ():
                    name = os.path.basename(str(path))
                    if name.endswith(".md") and name not in RULES and "/.codex/" not in path and "/.claude/" not in path:
                        documents.pop(path, None)
                        documents[path] = True
            elif block["type"] == "tool_result":
                used = calls.pop(block["tool_use_id"])
                what = (used["input"]["command"] if used["name"] == "Bash" else
                        "%s %s" % (used["name"], json.dumps(used["input"], ensure_ascii=False)))
                failed.pop(what, None)   # what worked later is solved
                if block["is_error"] and block["content"].strip() and block["content"] != codex_transcript.DECLINED:
                    failed[what] = block["content"]
    return said, answers, list(documents), list(failed.items()), steps, summary


def newest(texts, each, total):
    """The last ones that fit in `total`, oldest first."""
    kept = []
    for text in reversed(texts):
        text = clip(text, each)
        if kept and total < len(text):
            break
        kept.append(text)
        total -= len(text)
    return kept[::-1]


def summarize(rows, branch, head):
    said, answers, documents, failed, steps, summary = collect(rows)
    current = next((step["content"] for step in steps if step["status"] != "completed"), None)
    out = ["## 交接", MADE,
           "- 计划、判据、设计文档的路径 [handoff:docs]：" + ("本会话读过或改过的文档，最近的在后" if documents else "无")]
    out += ["  - " + clip(path, 300) for path in documents[-10:]]
    out += ["- 当前分支，起点 tree 或起点提交 [handoff:origin]：%s，压缩时的 HEAD 是 %s" % (branch or "（没有分支）", head),
            "- 做到计划的第几步，这一步完成到哪 [handoff:progress]：" + ("" if steps else "没有计划列表，见下面 Current Work")]
    out += ["  - %s：%s" % (STATUS.get(step["status"], step["status"]), clip(step["content"], 200)) for step in steps[:20]]
    out += ["- 下一步要做的第一件事 [handoff:next]：" + (clip(current, 200) if current else "见下面 Current Work"),
            "- 未解决的报错 [handoff:errors]：" + ("之后没有再成功过的，最近的在后" if failed else "无")]
    for what, output in failed[-3:]:
        out += [quoted(clip(what, 200), "  "), quoted(clip(output, 400, end=True), "  ")]
    out += ["- 用户的口头约束 [handoff:constraints]：没有单独整理，用户原话见下面 All user messages",
            "- 改过但还没提交的文件清单 [handoff:files]：见上面 S1 头部的“改动路径”",
            "", "## All user messages（最近的在后，逐字）"]
    out += [quoted(text) + "\n" for text in newest(said, 600, 2400)] or ["无"]
    out += ["", "## Current Work（最后两条回复，最近的在后）"]
    out += [quoted(clip(text, 900)) + "\n" for text in answers[-2:]] or ["无"]
    if summary:
        out += ["模型自己写的压缩摘要：", quoted(clip(summary, 1500))]
    out += ["", "## Pending Tasks", "见上面的计划列表和 S1 头部的未关闭 Event。", "", "## Optional Next Step", "见上面的“下一步要做的第一件事”。"]
    return "\n".join(out)


def main():
    data = json.load(sys.stdin)
    # A sub-agent compacts under its parent's session id.
    if data.get("agent_id") or os.environ.get("DRSG_COMPACT_HANDOFF", "1") != "1" or not data.get("transcript_path"):
        return
    project = compact_handoff.project_path()
    records = importlib.import_module(compact_handoff.READERS[os.environ["DRSG_HARNESS"]])
    data["compact_summary"] = summarize(records.rows(data["transcript_path"]),
                                        compact_handoff.git_value(project, "branch", "--show-current"),
                                        compact_handoff.git_value(project, "rev-parse", "HEAD"))
    compact_handoff.write_record(data)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        compact_handoff.diagnose("handoff was not saved (%s)" % type(exc).__name__)
