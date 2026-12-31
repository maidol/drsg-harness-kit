#!/usr/bin/env python3
"""The Event-lane menu of a `dsh web` session: `dsh-lanes.py <project>`, run by dsh-hook.py.

stdin has the session, `again` when the user typed /lane, and after a question the
user's `answer` and the `sure` that came with the question. Prints
{"question": what to ask, "sure": the lanes it is about}, {"lanes": "a,b"} when that is
settled ("" for the default lane), or {} when nothing changes. With `told` it prints
{"context": the line that tells the model its lanes}, with `label` {"text": the label in
the page, "hint": what it says under the mouse}. dsh-plugin.mjs asks and remembers.
"""
import importlib.util
import json
import os
import re
import sys
import time

import codex_project
import event

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT, GO_ON, BACK = "默认车道", "继续", "重新选"
HINT = "可以选几条，也可以填新的名字，多个用逗号隔开。"
KEPT = 90 * 86400   # a choice nobody opened the session of since is forgotten


def picker():
    """The menu of `claude` and `codex`; this one lists the same lanes."""
    spec = importlib.util.spec_from_file_location("lane_picker", os.path.join(HERE, "claude-lane-picker.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def forget():
    """Drop the choices of sessions that were not opened for long."""
    folder = os.path.join(codex_project.memory_dir(), "dsh-lanes")
    for entry in os.scandir(folder) if os.path.isdir(folder) else ():
        if time.time() - entry.stat().st_mtime > KEPT:
            os.remove(entry.path)


def answered(answer):
    """(names the user chose, what is wrong with them)."""
    chosen = answer["selected"]
    names = [name for name in chosen if name != DEFAULT] + re.findall(r"[^,，\s]+", answer.get("custom") or "")
    wrong = [name for name in names if not event.LANE_RE.fullmatch(name)]
    if wrong:
        return names, "车道名只能用字母、数字、点、下划线和连字符：%s。" % "、".join(wrong)
    return names, "默认车道不能和别的车道一起选。" if names and DEFAULT in chosen else ""


def others(state, lane):
    """The lease of another session that has the lane, or None."""
    lease = event.live_lease(state, lane)
    return lease if lease and (lease["pid"], lease["session_id"]) != event.named_session() else None


def label(project, given):
    """As the status line of Claude Code says it (lane-label.py), and which lanes the session waits for."""
    hint = "启动 dsh web 时用 DRSG_EVENT_LANES 定的，不能在这里更换" if given.get("declared") else "输入 /lane 更换"
    if "lanes" not in given:
        return {"text": "不接 Event", "hint": hint}
    state = event.poller_state(project)
    lanes = given["lanes"].split(",") if given["lanes"] else [event.DEFAULT_LANE]
    waits = [lane for lane in lanes if others(state, lane)]
    which = "" if waits == lanes else ",".join(waits) + " "
    return {"text": "lane:" + (given["lanes"] or "default") + ("（%s排队）" % which if waits else ""), "hint": hint}


def step(project, given):
    again, answer = given.get("again"), given.get("answer")
    listed = os.path.isfile(os.path.join(project, ".drsg", "lanes"))
    if not listed and not again:
        return {"lanes": ""}
    if given.get("sure") and answer["selected"] == [GO_ON]:
        return {"lanes": given["sure"]}
    menu = picker()
    hook = menu.load_module("session_start", os.path.join(HERE, "templates", "hooks", "session_start.py"))
    state, problem = event.poller_state(project), ""

    def holder(lane):
        """Who has the lane, unless it is nobody or this session."""
        lease = others(state, lane)
        if not lease:
            return ""
        return "会话 %s，pid %s，%s" % (str(lease["session_id"]).replace("session-", "", 1)[:8], lease["pid"],
                                     menu.idle_text(hook, project, lease))

    if answer and not given.get("sure"):
        names, problem = answered(answer)
        if not names and not answer["selected"] and again:
            return {}
        lanes = ",".join(sorted(set(names)))
        taken = ["车道 %s（%s）" % (name, holder(name)) for name in sorted(set(names)) if not problem and holder(name)]
        if taken:
            return {"sure": lanes, "question": {
                "id": "lane", "header": "Event", "question": "%s有别的会话负责，这个会话会只读排队。继续？" % "、".join(taken),
                "options": [{"label": GO_ON}, {"label": BACK}]}}
        if not problem:
            return {"lanes": lanes}
    try:
        lanes = menu.candidates(project, event)[0] if listed else event.lane_leases(state)
    except ValueError as error:   # a name in .drsg/lanes that cannot be one
        lanes, problem = event.lane_leases(state), str(error)
    now = "是 " + ("、".join(given["lanes"].split(",")) or DEFAULT) if given.get("chosen") else "没选，不接 Event"
    return {"question": {
        "id": "lane", "header": "Event",
        "question": "这个会话改用哪条 Event 车道？现在%s，跳过就不换。" % now if again else "这个会话用哪条 Event 车道？跳过就用默认车道。",
        "detail": problem + HINT, "multiSelect": True,
        "options": [{"label": label, "description": holder(lane) or "空闲可用"}
                    for label, lane in [(DEFAULT, event.DEFAULT_LANE)] + [(lane, lane) for lane in lanes]]}}


def main():
    project, given = sys.argv[1], json.load(sys.stdin)
    if given.get("told"):
        sys.path.insert(0, os.path.join(HERE, "templates", "hooks"))
        import drsg_hook_common as common
        result = {"context": common._owner_context(project, given["session_id"], "/lane")}
    elif given.get("label"):
        result = label(project, given)
    else:
        result = step(project, given)
        if "lanes" in result:
            forget()
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main()
