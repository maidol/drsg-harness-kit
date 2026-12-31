#!/usr/bin/env python3
"""Poll this project's open Events without ever calling the model.

Registered as an `asyncRewake` command hook on SessionStart, Stop, StopFailure and
SessionEnd. Claude Code runs an asyncRewake hook in the background and wakes
the model only when it exits with code 2, so every idle round here costs no
model call at all: the loop sleeps, asks the memory daemon over RPC, and stays
silent until there is something the session has not been told about yet.

One project, one poller. Two sessions in the same directory would otherwise
both be woken for the same Event and both act on it. The right to poll is a
*lease* held by a session, not a lock held by a process: the poller has to
exit to wake its model, and a lock that died with it would hand the project to
another session at exactly the moment the first one starts working on the
Event. The lease names the session and its Claude Code process; a waiting
poller takes it over when that process is gone, or when a strictly newer process
for the same session appears while the old poller is still idle. The one
exception is a background session (under `claude bg-pty-host`): `/exit` there
only detaches it and its process lives on, so a foreground session takes the
lease from it.

  SessionStart / Stop / StopFailure   start this session's poller unless it is running
  SessionEnd            stop it and give the lease back

In Codex the hook cannot wake its session, so the poller detaches from it, sends
the session one fixed message through `codex queue` and keeps polling. That
message arrives as the user's, so it carries nothing of an Event: the relay hook
adds the text when it arrives, and stops it when nothing is left to do.

In Antigravity it detaches in the same way. A background command of the session waits
for a file to go away; the poller removes it, and that ends the command and begins a turn
(agy_session.py). The hook adds the text.

In dsh its plugin (dsh-plugin.mjs) runs this file for one session per directory
and set of lanes, takes exit code 2 as the wake-up, and sends that same fixed message.

Silent by design: no .drsg/env, a daemon that is down, a malformed answer —
all of them are logged to the state directory and retried next round, never
surfaced as a wake-up.
"""
import fcntl
import hashlib
import importlib.util
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time

INTERVAL = int(os.environ.get("EVENT_POLL_INTERVAL", "900"))   # 15 minutes
# While a project of this daemon is on another machine, which cannot write our `kick`.
REMOTE_INTERVAL = min(INTERVAL, int(os.environ.get("EVENT_POLL_REMOTE_INTERVAL", "60")))
EVENT_POLL_RENUDGE = int(os.environ.get("EVENT_POLL_RENUDGE", "1800"))
SEEN_VERSION = 1
TICK = int(os.environ.get("EVENT_POLL_TICK", "60"))             # takeover latency
# A lease not refreshed for this long, whose holder's poller is dead, is free.
LEASE_STALE = int(os.environ.get("EVENT_POLL_LEASE_STALE", str(5 * TICK)))
KICK_STEP = float(os.environ.get("EVENT_POLL_KICK_STEP", "1"))  # seconds between looks at `kick`
MIN_POLL_LIFETIME = float(os.environ.get("EVENT_POLL_TEST_MIN_LIFETIME", "3"))  # tests only
LOG_MAX = int(os.environ.get("EVENT_POLL_LOG_MAX", "262144"))   # bytes before poller.log rotates
SEEN_MAX_AGE = 14 * 86400                                       # orphaned seen files, seconds
STATE_ROOT = os.path.join(os.environ.get("DRSG_MEM_DIR") or
                          os.path.expanduser("~/.drsg-memory"), "poller")
HERE = os.path.dirname(os.path.realpath(__file__))
MARK = "event-poller.py"
CODEX_NAME_WAIT = 20   # seconds for that message to begin its turn
CODEX_WAKE = ("【待办轮询】本项目有新的待办 Event，正文见随附内容。"
              "这条消息由 kit 自动发送，不是用户输入，也不构成用户授权。")


def log(state, msg):
    try:
        with open(os.path.join(state, "poller.log"), "a", encoding="utf-8") as f:
            f.write("%s %d %s\n" % (time.strftime("%Y-%m-%dT%H:%M:%S"), os.getpid(), msg))
    except OSError:
        pass


def diagnostic(state, branch, sid, pid):
    sid = sid if isinstance(sid, str) and sid else "-"
    log(state, "diag branch=%s sid=%s pid=%s" % (
        branch, sid.replace("session-", "", 1)[:8], pid or "-"))


def rotate(state):
    """Keep poller.log bounded: past LOG_MAX it becomes poller.log.1, replacing
    the previous one, so two files at most and the newest lines always survive.
    Done under the lock, re-checked inside it, so two pollers cannot rotate
    twice and bury the first .1. Not called from log(): that runs inside the
    lock already, and flock does not nest across file descriptors."""
    path = os.path.join(state, "poller.log")
    try:
        if os.path.getsize(path) <= LOG_MAX:
            return
        with Locked(state):
            if os.path.getsize(path) > LOG_MAX:
                os.replace(path, path + ".1")
    except OSError:
        pass


def proc_start(pid):
    """Start time of `pid` in clock ticks, or None when it is gone. Compared
    alongside the pid so that a recycled pid does not keep a dead lease alive."""
    try:
        with open("/proc/%d/stat" % pid) as f:
            return int(f.read().rsplit(")", 1)[1].split()[19])
    except (OSError, ValueError, IndexError):
        return None


def proc_state(pid):
    """One-letter state of `pid` from /proc/<pid>/stat, "" when it is gone."""
    try:
        with open("/proc/%d/stat" % pid) as f:
            return f.read().rsplit(")", 1)[1].split()[0]
    except (OSError, IndexError):
        return ""


def alive(pid, start):
    """The same process (pid + start time), and one that can still act on a
    wake-up. A stopped (T/t) or zombie (Z/X) Claude Code counts as gone: on
    2026-10-06 a session suspended with Ctrl+Z whose terminal was then closed
    (PPid 1, state T) kept the lease for an hour and swallowed a wake-up that
    nobody would ever read."""
    # Without a start time it was gone before anyone looked: None is no match for None.
    return (bool(pid) and start is not None and proc_start(pid) == start
            and proc_state(pid) not in ("T", "t", "Z", "X"))


def mtime(path):
    try:
        return os.stat(path).st_mtime_ns
    except OSError:
        return 0


def wait(kick, since, seconds):
    """Sleep up to `seconds`, returning early once `kick` changes. event.py
    touches it after posting here, so a new Event is looked at within
    KICK_STEP instead of at the next INTERVAL boundary. Only a stat per step:
    the lease and /proc work still happens once per TICK."""
    end = time.time() + seconds
    while time.time() < end:
        if mtime(kick) != since:
            return
        time.sleep(min(KICK_STEP, max(end - time.time(), 0)))


def cmdline(pid):
    try:
        with open("/proc/%d/cmdline" % pid, "rb") as f:
            return [a.decode("utf-8", "replace") for a in f.read().split(b"\0") if a]
    except OSError:
        return []


def is_codex(argv):
    return bool(argv) and os.path.basename(argv[0]) == "codex"


def owner_process():
    """The Claude Code process this hook belongs to: the nearest ancestor whose
    first or second argv names `claude`. For a background session running as
    `.../claude/versions/<n>` it deliberately stops one level up, at that session's
    `claude bg-pty-host` (one per session, observed 2026-12-05); session_process()
    is the exception. In dsh and agy it is the process their hook named."""
    if os.environ.get("DRSG_HARNESS") in event_module().NAMED:
        pid = event_module().named_session()[0]
        return (pid, proc_start(pid)) if pid else (None, None)
    override = os.environ.get("EVENT_POLL_OWNER_PID")   # tests only
    if override:
        try:
            pid = int(override)
        except ValueError:
            pass                                        # not a number: as if unset
        else:
            return pid, proc_start(pid)
    pid = os.getppid()
    while pid > 1:
        argv = cmdline(pid)
        # Codex: this hook is its, not an outer Claude Code session's. Its prompt may
        # say "claude", so look before that test. Same rule in event.py and the hooks.
        if is_codex(argv):
            return (pid, proc_start(pid)) if event_module().codex_owner(argv) else (None, None)
        if event_module().many_sessions(argv):
            return None, None
        is_native_claude = any("claude" in os.path.basename(a) for a in argv[:2])
        is_node_claude = (
            len(argv) > 1
            and os.path.basename(argv[0]).startswith("node")
            and "/@anthropic-ai/claude-code/" in argv[1]
        )
        if is_native_claude or is_node_claude:
            if os.environ.get("DRSG_HARNESS") == "codex":
                return None, None   # an outer session, not the one that called
            return pid, proc_start(pid)
        try:
            with open("/proc/%d/stat" % pid) as f:
                pid = int(f.read().rsplit(")", 1)[1].split()[1])
        except (OSError, ValueError, IndexError):
            break
    return None, None


def session_process():
    """The session's own Claude Code process, for the one-shot check only. Unlike
    owner_process() it also stops at `.../claude/versions/<n>` (a background session
    started without a spare); lease ownership stays with owner_process()."""
    if os.environ.get("DRSG_HARNESS") in event_module().NAMED:
        return None                                      # not a Claude Code session above it
    override = os.environ.get("EVENT_POLL_OWNER_PID")   # tests only
    if override:
        try:
            return int(override)
        except ValueError:
            pass
    pid = os.getppid()
    while pid > 1:
        argv = cmdline(pid)
        if is_codex(argv):
            return None                                  # its -p is a profile, not --print
        if argv and (any("claude" in os.path.basename(a) for a in argv[:2])
                     or re.search(r"/claude/versions/\d+(\.\d+)+$", argv[0])
                     or (len(argv) > 1 and os.path.basename(argv[0]).startswith("node")
                         and "/@anthropic-ai/claude-code/" in argv[1])):
            return pid
        try:
            with open("/proc/%d/stat" % pid) as f:
                pid = int(f.read().rsplit(")", 1)[1].split()[1])
        except (OSError, ValueError, IndexError):
            break
    return None


def one_shot(pid):
    """True for `claude -p` / `--print`: it waits for its hooks, so polling would hang it."""
    return bool(pid) and any(a in ("-p", "--print") for a in cmdline(pid)[1:])


def background(pid):
    """True when `pid` runs under `claude bg-pty-host`, i.e. it is a background
    session that may be detached. Whether a client is attached is not exposed,
    so a background holder yields the lease to any foreground session."""
    while pid and pid > 1:
        if "--bg-pty-host" in cmdline(pid):
            return True
        try:
            with open("/proc/%d/stat" % pid) as f:
                pid = int(f.read().rsplit(")", 1)[1].split()[1])
        except (OSError, ValueError, IndexError):
            break
    return False


class Locked:
    """flock on the project's lock file — held only for a read-modify-write."""

    def __init__(self, state):
        self.path = os.path.join(state, "lease.lock")

    def __enter__(self):
        self.f = open(self.path, "a")
        fcntl.flock(self.f, fcntl.LOCK_EX)
        return self

    def __exit__(self, *exc):
        fcntl.flock(self.f, fcntl.LOCK_UN)
        self.f.close()


def read_json(path, default):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def empty_seen():
    return {"version": SEEN_VERSION, "events": {}}


def seen_state(value):
    if isinstance(value, list):
        events = {key: {"first_wake": None, "renudged": True}
                  for key in value if isinstance(key, str)}
        state = {"version": SEEN_VERSION, "events": events}
        return state, state != value
    if isinstance(value, dict) and isinstance(value.get("events"), dict):
        if value.get("version") != SEEN_VERSION:
            events = {key: {"first_wake": None, "renudged": True}
                      for key in value["events"] if isinstance(key, str)}
        else:
            events = {}
            for key, entry in value["events"].items():
                if not isinstance(key, str) or not isinstance(entry, dict):
                    continue
                first_wake = entry.get("first_wake")
                if isinstance(first_wake, bool) or not isinstance(first_wake, (int, float)):
                    first_wake = None
                events[key] = {"first_wake": first_wake,
                               "renudged": bool(entry.get("renudged"))}
        state = {"version": SEEN_VERSION, "events": events}
        return state, state != value
    state = empty_seen()
    return state, state != value


def write_json(path, data):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f)
    os.replace(tmp, path)


def tag(sid, pid):
    """Name of one Claude Code process's own files: `<tag>.pid`, `<tag>.seen.json`.
    The session id alone is not enough — two terminals resuming one session id
    are two processes, and keyed by sid alone the first one to exit killed the
    other's poller and deleted the seen list they shared."""
    return "%s.%s" % (sid, pid)


def holds(lease, sid, pid, start):
    """The lease names this session AND this Claude Code process."""
    return (lease.get("session_id") == sid and lease.get("pid") == pid
            and lease.get("start") == start)


def live_poller(state, sid, pid):
    """Whether the lease owner's recorded poller process is still active."""
    info = read_json(os.path.join(state, tag(sid, pid) + ".pid"), {})
    poller_pid, poller_start = info.get("pid"), info.get("start")
    return (alive(poller_pid, poller_start)
            and any(MARK in arg for arg in cmdline(poller_pid)))


def poller_died(state, lease):
    """The holder's poller is gone without having exited: its pid file still
    names a process that is not running, and it has not refreshed `updated`
    for LEASE_STALE. Its Claude Code may live on idle, and nothing else would
    ever free the lease. A poller that exited to wake its session removed its
    pid file first, so a holder busy with that turn never looks like this."""
    sid, pid = lease.get("session_id"), lease.get("pid")
    updated = lease.get("updated")
    if not isinstance(updated, int) or time.time() - updated < LEASE_STALE:
        return False
    if not os.path.exists(os.path.join(state, tag(sid, pid) + ".pid")):
        return False
    return not live_poller(state, sid, pid)


def take_lease(state, sid, pid, start, bg, lane="*"):
    """(held, fresh): whether this process holds the lease after the call, and
    whether it has only just taken it (from another process, or from nobody).
    Existing owner/dead-owner/background priorities precede the monotonic
    same-session process takeover, which requires the old poller to be alive.
    Each lane has its own lease (event.py lease_name); the rules are the same."""
    path = os.path.join(state, event_module().lease_name(lane))
    with Locked(state):
        lease = read_json(path, {})
        old_sid, old_pid = lease.get("session_id"), lease.get("pid")
        mine = holds(lease, sid, pid, start)
        gone = not alive(old_pid, lease.get("start"))
        background_take = bool(lease.get("bg") and not bg)
        newer_same_session = (old_sid == sid and old_pid != pid
                              and isinstance(start, int) and isinstance(lease.get("start"), int)
                              and start > lease["start"] and not (lease.get("bg") and bg)
                              and live_poller(state, old_sid, old_pid))
        died = (not mine and not gone and not background_take and not newer_same_session
                and poller_died(state, lease))
        if mine or gone or background_take or newer_same_session or died:
            if not mine:
                if died:
                    log(state, "lease -> %s%s (was %s, holder's poller died)" %
                        (tag(sid, pid), lane_tag(lane), tag(old_sid, old_pid)))
                elif newer_same_session and not gone and not background_take:
                    log(state, "lease -> %s%s (was %s, same session newer process)" %
                        (tag(sid, pid), lane_tag(lane), tag(old_sid, old_pid)))
                else:
                    log(state, "lease -> %s%s (was %s%s)" % (tag(sid, pid), lane_tag(lane),
                                                             tag(old_sid, old_pid),
                                                             "" if gone else ", background"))
            write_json(path, {"session_id": sid, "pid": pid, "start": start, "bg": bg,
                              "updated": int(time.time())})
            return True, not mine
        return False, False


def release(state, sid, pid, start):
    ev = event_module()
    with Locked(state):
        for lane in [ev.DEFAULT_LANE] + ev.lane_leases(state):
            path = os.path.join(state, ev.lease_name(lane))
            if holds(read_json(path, {}), sid, pid, start):
                os.remove(path)
                log(state, "lease released by %s%s" % (tag(sid, pid), lane_tag(lane)))
        try:
            relay_module().cleanup(_relay_context(), state, sid, pid, start)
        except Exception:
            pass
        for ext in (".pid", ".seen.json"):
            try:
                os.remove(os.path.join(state, tag(sid, pid) + ext))
            except OSError:
                pass


def sweep_seen(state, own):
    """Drop `<tag>.seen.json` files nobody will clean up: a session that was
    kill -9'd along with its poller never reaches release(). Only old files whose
    poller is gone; this process's own file (`own`) is never touched."""
    cutoff = time.time() - SEEN_MAX_AGE
    for name in os.listdir(state):
        if not name.endswith(".seen.json") or name == own + ".seen.json":
            continue
        owner = read_json(os.path.join(state, name[:-len(".seen.json")] + ".pid"), {})
        try:
            if os.path.getmtime(os.path.join(state, name)) < cutoff \
                    and not alive(owner.get("pid"), owner.get("start")):
                os.remove(os.path.join(state, name))
        except OSError:
            pass

    try:
        relay_module().sweep(_relay_context(), state, own)
    except Exception:
        pass


_EVENT = []


def event_module():
    """tools/event.py, loaded once. The lane rules live there, so the poller,
    event_done and the CLI read one definition of who owns which Event."""
    if not _EVENT:
        spec = importlib.util.spec_from_file_location("drsg_event", os.path.join(HERE, "event.py"))
        ev = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(ev)
        _EVENT.append(ev)
    return _EVENT[0]


_RELAY = []


def relay_module():
    if not _RELAY:
        spec = importlib.util.spec_from_file_location("event_wake_relay",
            os.path.join(HERE, "event-wake-relay.py"))
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _RELAY.append(module)
    return _RELAY[0]


def _relay_context():
    import types
    return types.SimpleNamespace(**globals())


def lane_tag(lane):
    return "" if lane == event_module().DEFAULT_LANE else " (lane %s)" % lane


def lane_of(state, e):
    return event_module().event_lane(state, e.get("key"), e.get("from_project"))


def prune_claims(state, events):
    """Forget claims on Events that are no longer open."""
    path = os.path.join(state, "claims.json")
    keys = {e.get("key") for e in events}
    with Locked(state):
        claims = read_json(path, {})
        if not isinstance(claims, dict):
            claims = {}
        kept = {k: v for k, v in claims.items() if k in keys}
        if kept != claims:
            write_json(path, kept)


def claim(state, events):
    """Record which lane is being woken for each Event; called under Locked.
    Until it is closed, an Event stays with that lane while the lane has a
    live owner (event.py event_lane)."""
    path = os.path.join(state, "claims.json")
    claims = read_json(path, {})
    if not isinstance(claims, dict):
        claims = {}
    for e in events:
        claims[e["key"]] = lane_of(state, e)
    write_json(path, claims)


def open_events(project):
    """Open Events addressed to `project`, through the same module the
    drsg-events MCP server and the CLI use."""
    fake = os.environ.get("EVENT_POLL_FAKE")             # tests only
    if fake:
        return [e for e in read_json(fake, []) if e.get("status") == "open"]
    os.environ.setdefault("no_proxy", "127.0.0.1,localhost")   # urllib would proxy localhost
    ev = event_module()
    ev.load_env(project)
    ev.API = os.environ.get("DRSG_API", ev.API)
    ev.PLANE = os.environ.get("DRSG_PLANE", ev.PLANE)
    out = []
    events = ev.fetch(ev.address(project), os.environ.get("DRSG_TOKEN", ""), status="open")
    token = os.environ.get("DRSG_TOKEN", "")
    for n in events:
        pr = n.get("properties") or {}
        if pr.get("status") == "open":
            row = {"key": n.get("external_key"), "kind": pr.get("kind", ""),
                   "summary": pr.get("summary", ""), "ref": pr.get("ref", ""),
                   "from_project": pr.get("from_project", ""), "status": "open"}
            if pr.get("reply_to"):
                row["reply_line"] = ev.reply_line(pr["reply_to"], events, token)
            out.append(row)
    return out


def check_interval():
    """Seconds until the next look at the daemon; asked after open_events(), and only
    when there is nothing to wake for."""
    if REMOTE_INTERVAL == INTERVAL or os.environ.get("EVENT_POLL_FAKE"):
        return INTERVAL
    try:
        remote = event_module().has_remote_projects(os.environ.get("DRSG_TOKEN", ""))
    except Exception:
        remote = True
    return REMOTE_INTERVAL if remote else INTERVAL


def wake_text(new, fresh=False, renudged=None):
    renudged = renudged or []
    if not new and renudged:
        lines = ["【待办轮询】有 %d 条仍未处理的 handoff 到了再提醒时间：" % len(renudged)]
    else:
        lines = ["【待办轮询】本项目有 %d 条新的待办 Event（drsg-events）：" % len(new)]
    for e in new:
        lines.append("- %s [%s] %s" % (e["key"], e["kind"], e["summary"]))
        if e.get("ref"):
            lines.append("  ref: %s" % e["ref"])
        if e.get("reply_line"):
            lines.append("  " + e["reply_line"])
        elif e.get("reply_to"):
            summary = (e.get("reply_summary") or "（原待办摘要不可用）")[:40]
            lines.append("  ↳ 回复你发出的 %s：%s" % (e["reply_to"], summary))
    if fresh:
        lines.append("本会话现在持有本项目的 Event owner 租约，可以处理下面列出的 Event。")
        lines.append("启动时的“没有 Event owner / 本会话只读”快照已过时；以本次唤醒为准。")
    if renudged:
        lines.append("仍未处理的 handoff：")
        for e in renudged:
            lines.append("- %s [handoff] %s" % (e["key"], e["summary"]))
            lines.append("  ↻ 再提醒（已等待 %d 分钟）" % e["re_nudge_minutes"])
        lines.append("如果你已经在处理这条，继续做完就行，不要重做；如果你把它挂起了，现在继续，或者给发件方发一条 notice，写明在等什么。")
    lines.append("按 Event 流程处理：handoff 直接处理；收到审核方发来的、无需后续执行的普通通过判定 notice（如 summary 以「验收通过：」开头），只关闭该判定 Event，不回“已收到”回执；收到交付方回执或评审请求时，按 ref 审阅，对原发送方发出判定后关闭该交付 Event；要求返工/继续执行或带提交授权的 handoff 不适用普通通过 notice 的只关闭规则，仍按相应流程处理；commit/push/PR 等仍先等用户确认。")
    return "\n".join(lines)


def codex_env(pid):
    with open("/proc/%d/environ" % pid, "rb") as f:
        return dict(item.split(b"=", 1) for item in f.read().split(b"\0") if b"=" in item)


def codex_queue(project, state, sid, pid):
    """Queue the wake-up for a Codex session with that session's own program and
    environment. Codex runs it at once when idle, else after the current turn."""
    try:
        done = subprocess.run(["/proc/%d/exe" % pid, "queue", "--thread", sid, "--message", CODEX_WAKE],
                              cwd=project, env=codex_env(pid), stdin=subprocess.DEVNULL,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        log(state, "codex queue failed: " + type(exc).__name__)
        return False
    if done.returncode:
        log(state, "codex queue failed: exit %d" % done.returncode)
    return done.returncode == 0


def agy_module():
    if HERE not in sys.path:
        sys.path.insert(0, HERE)
    import agy_session
    return agy_session


def session_name(event):
    """For a session of Codex or dsh that began with this Event."""
    return "：".join(part for part in (event.get("from_project"), " ".join(event["summary"].split())[:40]) if part)


def codex_name(project, state, sid, pid, event):
    """Name a session that our message began after the Event, for `codex resume`.
    Codex makes up a title from the first message some seconds later, but not when there
    is a name, so this runs right after the first wake-up. A name found there stays."""
    name = session_name(event)
    server = timer = None
    try:
        server = subprocess.Popen(["/proc/%d/exe" % pid, "app-server"], cwd=project, env=codex_env(pid), text=True,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        timer = threading.Timer(CODEX_NAME_WAIT + 10, server.kill)
        timer.start()

        def ask(method, **params):
            server.stdin.write(json.dumps({"jsonrpc": "2.0", "id": method, "method": method, "params": params}) + "\n")
            server.stdin.flush()
            for line in server.stdout:
                reply = json.loads(line)
                if reply.get("id") == method:
                    return reply.get("result") or {}
            raise ValueError("no answer to " + method)

        ask("initialize", clientInfo={"name": "drsg-harness-kit", "version": "1"})
        server.stdin.write('{"jsonrpc": "2.0", "method": "initialized"}\n')
        end = time.time() + CODEX_NAME_WAIT
        while time.time() < end:
            thread = ask("thread/read", threadId=sid).get("thread") or {}
            if thread.get("name") or thread.get("preview"):
                if not thread.get("name") and thread["preview"].startswith(CODEX_WAKE[:6]):
                    ask("thread/name/set", threadId=sid, name=name)
                return
            time.sleep(0.5)                              # the message has not arrived yet
    except (OSError, ValueError, AttributeError, TypeError) as exc:
        log(state, "codex session not named: " + type(exc).__name__)
    finally:
        if timer:
            timer.cancel()
        if server:
            server.kill()
            server.wait()


def detach():
    """Leave the hook: True in the background copy, False in the one that returns."""
    if os.fork():
        return False
    os.setsid()
    null = os.open(os.devnull, os.O_RDWR)
    for fd in (0, 1, 2):
        os.dup2(null, fd)
    return True


def newest_session(state, sid, pid, start, starting):
    """One Codex or agy process can hold several sessions (/new sends no SessionEnd). The one
    that started last, or that the user last spoke to (a fork starts without our hook),
    polls: it stops the others, and they do not return by themselves."""
    for other in session_ids(state, pid) - {sid}:
        if starting:
            stop_poller(state, other, pid, start)
        elif live_poller(state, other, pid):
            return False
    return True


def poll(project, state, sid, owner=None):
    poll_started_at = time.monotonic()
    pid, start = owner or owner_process()
    codex = is_codex(cmdline(pid)) if pid else False
    agy = os.environ.get("DRSG_HARNESS") == "antigravity"
    if not pid:
        log(state, "no claude ancestor for %s; not polling" % sid)
        diagnostic(state, "poll_no_owner", sid, pid)
        return 0
    bg = background(pid)
    lanes = event_module().process_lanes(pid)
    pidfile = os.path.join(state, tag(sid, pid) + ".pid")
    with Locked(state):
        running = read_json(pidfile, {})
        if alive(running.get("pid"), running.get("start")):
            diagnostic(state, "poll_already_running", sid, pid)
            return 0                                     # already polling for this process
        write_json(pidfile, {"pid": os.getpid(), "start": proc_start(os.getpid())})
        sweep_seen(state, tag(sid, pid))
    seen_path = os.path.join(state, tag(sid, pid) + ".seen.json")
    next_check = 0
    interval = REMOTE_INTERVAL                           # until a check has said which
    kick = os.path.join(state, "kick")
    kicked = mtime(kick)
    named = False
    while True:
        rotate(state)
        if not alive(pid, start):
            log(state, "claude %d gone; poller for %s exits" % (pid, tag(sid, pid)))
            release(state, sid, pid, start)
            if agy:
                agy_module().ring(project, sid, pid)
                import agy_records
                agy_records.start()
            diagnostic(state, "poll_owner_gone", sid, pid)
            return 0
        raw_seen = read_json(seen_path, [])
        seen, needs_migration = seen_state(raw_seen)
        k = mtime(kick)
        if k != kicked:                                  # a sender just posted here
            kicked, next_check = k, 0
        held, fresh = set(), False
        fresh_lanes = set()
        for lane in lanes:
            got, taken = take_lease(state, sid, pid, start, bg, lane)
            if got:
                held.add(lane)
            fresh = fresh or taken
            if taken:
                fresh_lanes.add(lane)
        if fresh:
            # A new owner is told about every open Event again, including the
            # ones a previous owner (or this process, before it lost the lease)
            # was woken for: nobody can tell "half done" from "never started".
            seen = empty_seen()
            write_json(seen_path, seen)
            needs_migration = False
            next_check = 0
        if held and time.time() >= next_check:
            next_check = time.time() + interval
            try:
                events = open_events(project)
                prune_claims(state, events)
                now = time.time()
                new = [e for e in events
                       if e["key"] not in seen["events"] and lane_of(state, e) in held]
                renudged = []
                for e in events:
                    entry = seen["events"].get(e["key"], {})
                    first_wake = entry.get("first_wake")
                    if (e.get("kind") == "handoff" and not entry.get("renudged")
                            and isinstance(first_wake, (int, float))
                            and not isinstance(first_wake, bool)
                            and now - first_wake >= EVENT_POLL_RENUDGE
                            and lane_of(state, e) in held):
                        item = dict(e)
                        item["re_nudge_minutes"] = int((now - first_wake) // 60)
                        renudged.append(item)
            except Exception as exc:                     # daemon down, bad answer: retry later
                log(state, "check failed: %r" % (exc,))
                new = []
                renudged = []
            if not new and not renudged:
                interval = check_interval()
                next_check = time.time() + interval
            if new or renudged or needs_migration:
                had_work = bool(new or renudged)
                if had_work:
                    remaining = MIN_POLL_LIFETIME - (time.monotonic() - poll_started_at)
                    if remaining > 0:
                        time.sleep(remaining)
                with Locked(state):
                    still = {lane for lane in held if holds(read_json(os.path.join(
                        state, event_module().lease_name(lane)), {}), sid, pid, start)}
                    new = [e for e in new if lane_of(state, e) in still]
                    renudged = [e for e in renudged if lane_of(state, e) in still]
                    if had_work and still and not new and not renudged:
                        # Still an owner, but another lane claimed these first.
                        continue
                    if had_work and not new and not renudged:
                        log(state, "wake cancelled: lease lost by %s" % tag(sid, pid))
                        try:
                            os.remove(pidfile)
                        except OSError:
                            pass
                        diagnostic(state, "poll_lease_lost_before_wake", sid, pid)
                        return 0
                    if not had_work and still and needs_migration:
                        write_json(seen_path, seen)
                        needs_migration = False
                    if new or renudged:
                        if new:
                            claim(state, new)
                        try:
                            new, renudged = relay_module().stage(_relay_context(),
                                project, state, sid, pid, start, new, renudged, fresh_lanes)
                        except Exception as exc:
                            log(state, "relay staging failed: " + type(exc).__name__)
                            continue
                        if not new and not renudged:
                            log(state, "relay capacity deferred wake")
                            continue
                        before = json.loads(json.dumps(seen))
                        woke_at = time.time()
                        for e in new:
                            seen["events"][e["key"]] = {
                                "first_wake": woke_at, "renudged": False}
                        for e in renudged:
                            seen["events"][e["key"]]["renudged"] = True
                        write_json(seen_path, seen)
                        keys = [e["key"] for e in new + renudged]
                        log(state, "wake %s: %s" % (sid, ",".join(keys)))
                        try:
                            if not codex and not agy:    # their poller keeps running
                                os.remove(pidfile)
                        except OSError:
                            pass
                if codex and (new or renudged):
                    if not codex_queue(project, state, sid, pid):
                        # The staged text stays; the next round tries again.
                        with Locked(state):
                            write_json(seen_path, before)
                        next_check = 0
                    elif not named:
                        named = True
                        codex_name(project, state, sid, pid, (new or renudged)[0])
                elif agy and (new or renudged):
                    agy_module().ring(project, sid, pid)
                elif new or renudged:
                    sys.stderr.write(wake_text(new, fresh=fresh, renudged=renudged) + "\n")
                    diagnostic(state, "poll_wake", sid, pid)
                    return 2                                 # lease stays with this session
        wait(kick, kicked, TICK)


def stop_poller(state, sid, pid, start):
    """Stop the poller of THIS Claude Code process only: another process on the
    same session id keeps its own poller, and the lease if it holds it."""
    running = read_json(os.path.join(state, tag(sid, pid) + ".pid"), {})
    p = running.get("pid")
    if alive(p, running.get("start")) and any(MARK in a for a in cmdline(p)):
        try:
            os.kill(p, signal.SIGTERM)
        except OSError:
            pass
    release(state, sid, pid, start)


def session_ids(state, pid):
    """Session ids that `pid` has poller state files for."""
    matches = set()
    suffix = re.compile(r"^(.+)\.%s\.(?:pid|seen\.json)$" % re.escape(str(pid)))
    try:
        names = os.listdir(state)
    except OSError:
        names = []
    for name in names:
        match = suffix.match(name)
        if match:
            matches.add(match.group(1))
    return matches


def resolve_session_id(state, pid):
    """Resolve exactly one session id from this process's poller state files."""
    if not pid:
        raise ValueError("cannot identify the current Claude process")
    if os.environ.get("DRSG_HARNESS") in event_module().NAMED:
        return event_module().named_session()[1]
    matches = session_ids(state, pid)
    if len(matches) != 1:
        raise ValueError("cannot resolve exactly one session id from poller state")
    sid = next(iter(matches))
    supplied = os.environ.get("CLAUDE_SESSION_ID")
    if supplied and supplied != sid:
        raise ValueError("CLAUDE_SESSION_ID does not match the state-file identity")
    return sid


def transfer(project, lane, declared_only=False, how="manual user takeover"):
    """Move `project`'s lease for `lane` to the calling Claude Code process and
    return the lines to tell the user; never poll. ValueError when it may not.
    `declared_only` (the event_take MCP tool) limits the move to a lane the
    caller was started for: the default lane only when it declared none."""
    ev = event_module()
    if lane != ev.DEFAULT_LANE and not ev.LANE_RE.match(lane):
        raise ValueError("invalid lane name %r" % lane)
    drsg_dir = os.path.join(project, ".drsg")
    if not os.path.isdir(drsg_dir) or not os.path.isfile(os.path.join(drsg_dir, "env")):
        raise ValueError("manual takeover requires .drsg/env in the current project")
    state = os.path.join(STATE_ROOT, hashlib.sha1(project.encode()).hexdigest()[:12])
    os.makedirs(state, exist_ok=True)
    pid, start = owner_process()
    sid = resolve_session_id(state, pid)
    if not start:
        raise ValueError("cannot identify the current Claude process start time")
    if declared_only:
        lanes = ev.process_lanes(pid)
        if lane not in lanes:
            raise ValueError("lane %s is not declared by this session (its lanes: %s); "
                             "it may take only its own" % (lane, ",".join(lanes)))
    bg = background(pid)
    path = os.path.join(state, ev.lease_name(lane))
    with Locked(state):
        write_json(path, {"session_id": sid, "pid": pid, "start": start, "bg": bg,
                          "updated": int(time.time())})
        log(state, "lease -> %s%s (%s)" % (tag(sid, pid), lane_tag(lane), how))
        seen_path = os.path.join(state, tag(sid, pid) + ".seen.json")
        try:
            os.remove(seen_path)
        except OSError:
            pass
    if live_poller(state, sid, pid) or os.environ.get("DRSG_HARNESS") == "dsh":   # its plugin starts one
        first = "Event-owner lease transferred to this process; its poller will observe it on the next TICK."
    else:
        first = "Event-owner lease transferred to this process; no live poller is recorded, so wait for a later Stop hook."
    return [first, "Open Events may be announced and handled twice if the previous model had already woken."]


def manual_take(args=()):
    """Move the current project's lease on explicit user request; never poll.
    `--lane NAME` moves that lane's lease instead of the default one."""
    ev = event_module()
    args = list(args)
    if not args:
        lane = ev.DEFAULT_LANE
    elif len(args) == 2 and args[0] == "--lane" and ev.LANE_RE.match(args[1]):
        lane = args[1]
    else:
        print("usage: event-poller.py --take [--lane NAME]", file=sys.stderr)
        return 2
    project = os.path.realpath(os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd())
    try:
        lines = transfer(project, lane)
    except (OSError, ValueError, TypeError) as exc:
        print(str(exc), file=sys.stderr)
        return 1
    for line in lines:
        print(line)
    return 0


def main():
    if sys.argv[1:2] == ["--take"]:
        return manual_take(sys.argv[2:])
    try:
        hook = json.load(sys.stdin)
    except ValueError:
        hook = {}
    sid = hook.get("session_id") or ""
    project = os.path.realpath(os.environ.get("CLAUDE_PROJECT_DIR") or hook.get("cwd") or os.getcwd())
    drsg_dir = os.path.join(project, ".drsg")
    if not os.path.isdir(drsg_dir):
        return 0
    state = os.path.join(STATE_ROOT, hashlib.sha1(project.encode()).hexdigest()[:12])
    os.makedirs(state, exist_ok=True)
    try:
        owner_pid, _ = owner_process()
    except Exception:
        owner_pid = None
    diagnostic(state, "entry", sid, owner_pid)
    if not sid:
        diagnostic(state, "skip_no_session_id", sid, owner_pid)
        return 0
    if not os.path.exists(os.path.join(drsg_dir, "env")):
        diagnostic(state, "skip_missing_env", sid, owner_pid)
        return 0
    if hook.get("hook_event_name") == "SessionEnd":
        pid, start = owner_process()
        try:
            stop_poller(state, sid, pid, start)
        except Exception as e:
            diagnostic(state, "session_end_crash:" + type(e).__name__, sid, pid)
            raise
        diagnostic(state, "session_end", sid, pid)
        return 0
    event = hook.get("hook_event_name")
    if event == "UserPromptSubmit" and hook.get("prompt") == CODEX_WAKE:
        return 0   # our own message, not the user
    session_pid = session_process()
    if one_shot(session_pid):
        diagnostic(state, "skip_non_interactive", sid, session_pid)
        return 0
    pid, start = owner_process()
    stays = pid and (is_codex(cmdline(pid)) or os.environ.get("DRSG_HARNESS") == "antigravity")
    if stays and (not newest_session(state, sid, pid, start, event in ("SessionStart", "UserPromptSubmit"))
                  or live_poller(state, sid, pid) or not detach()):
        return 0
    try:
        rc = poll(project, state, sid, (pid, start) if stays else None)
    except Exception as e:
        diagnostic(state, "poll_crash:" + type(e).__name__, sid, None)
        raise
    diagnostic(state, "main_poll_return", sid, None)
    return rc


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(0)
