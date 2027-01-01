#!/usr/bin/env python3
"""Write down what the agy sessions did whose window is closed, as at the end of a Claude Code session.

agy has no event for the end of a session. A session's file in ~/.drsg-memory/antigravity
names the process it last ran in; once that is gone, session_end.py gets the record. The poller of the
window runs this when the window closes, and every session that begins runs it for
the others. A session continued later is written down again, with all it did.

A session that was compacted and then closed gets its handoff here: agy-hook.py makes it
before the next call of the model, and there was none.
"""
import glob
import json
import os
import subprocess
import sys

import agy_session
import agy_transcript
import codex_project
import hook_run

HERE = os.path.dirname(os.path.abspath(__file__))
END = os.path.join(HERE, "templates", "hooks", "session_end.py")


def start(env=None):
    """Run it without waiting for it."""
    subprocess.Popen([sys.executable, os.path.abspath(__file__)], env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                     stderr=subprocess.DEVNULL, start_new_session=True)


def handoff(known, session, root, ended):
    """Save the handoff of a compaction that no hook has seen, with the time the session ended at."""
    if not agy_transcript.news(known["record"], known.get("read", 0))[1]:
        return
    env = codex_project.session_env(root, "antigravity")
    data = {"session_id": session, "cwd": root, "hook_event_name": "PostCompact", "trigger": "auto",
            "transcript_path": known["record"], "ended_at": ended}
    if "lanes" in known:   # it could own Events: for the next session of its lanes
        pid, began = known["process"]
        env.update(DRSG_AGENT_SESSION="%d:%s" % (pid, session), DRSG_EVENT_LANES=known["lanes"])
        data["owner_start"] = began
    hook_run.run([os.path.join(HERE, "codex_handoff.py")], json.dumps(data).encode(), env, 20)


def main():
    for path in glob.glob(os.path.join(codex_project.memory_dir(), "antigravity", "*.json")):
        try:
            with open(path, encoding="utf-8") as stream:
                known = json.load(stream)
            pid, began = known["process"]
            root = codex_project.find(known["cwd"], "antigravity")
            if not root or agy_session.runs(pid, began):
                continue
            # One of several that run this at a time creates the file; it goes with the session's own.
            os.close(os.open("%s.%d.%d.ended" % (path[:-len(".json")], pid, began), os.O_CREAT | os.O_EXCL))
            session, ended = os.path.basename(path)[:-len(".json")], int(os.path.getmtime(known["record"]))
            handoff(known, session, root, ended)
            raw = json.dumps({"session_id": session, "cwd": root, "hook_event_name": "SessionEnd",
                              "transcript_path": known["record"], "ended_at": ended}).encode()
            hook_run.run([END], raw, codex_project.session_env(root, "antigravity"), 60)
        except (OSError, ValueError, KeyError, TypeError):
            continue   # already written down, gone, or from an older version of the kit


if __name__ == "__main__":
    main()
