#!/usr/bin/env python3
"""Print the status line label for this session's Event lane.

The lane rules are drsg_hook_common._hook_lane_source(); this only calls it, so
the status line agrees with the hooks. Always prints a label and exits 0.
"""
import json
import os
import sys

sys.dont_write_bytecode = True   # leave no cache in the deployed hook templates


def label():
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "templates", "hooks"))
    import drsg_hook_common as hook

    pid = hook._claude_pid()
    # The rule answers "default lane" for a process it cannot read; say so instead.
    for name in ("cmdline", "environ"):
        with open("/proc/%d/%s" % (pid, name), "rb") as stream:
            stream.read(1)
    lanes, note = hook._hook_lane_source(pid)
    shown = "default" if lanes == ["*"] else ",".join(lanes)
    if note is None:   # a foreground session
        return "lane:" + shown
    return ("lane(bg?):" if note.startswith("认不出") else "lane(bg):") + shown


try:
    text = label()
except Exception:
    text = "lane:?"
if sys.argv[1:] == ["--json"]:
    text = json.dumps({"label": text}, separators=(",", ":"))
print(text, end="")
