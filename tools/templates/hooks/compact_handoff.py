#!/usr/bin/env python3
"""Persist a redacted compact summary outside the project tree.

On PreCompact it instead prints the managed compact-instructions block, which
Claude Code appends to the summary prompt as Additional Instructions.

PostCompact is deliberately best-effort: it never reads transcript content,
never calls a model, and never blocks Claude Code's normal compact flow.
"""
import datetime
import hashlib

try:
    import fcntl
except ImportError:
    fcntl = None
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import time
import uuid

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

try:
    from secret_redact import redact
except Exception:
    redact = None

try:
    import drsg_hook_common as _common
except Exception:
    _common = None

MAX_RECORDS = 10
# Agents whose record another script translates, and whose summary cannot be asked for a handoff.
READERS = {"codex": "codex_transcript", "antigravity": "agy_transcript"}
DEFAULT_TTL_HOURS = 72


def diagnose(message):
    print("[drsg-compact-handoff] " + message, file=sys.stderr)


def project_path():
    return os.path.realpath(os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd())


def storage_dir(project):
    base = os.environ.get("XDG_DATA_HOME") or os.path.join(
        os.path.expanduser("~"), ".local", "share")
    root = os.path.realpath(os.path.join(base, "drsg", "compact-handoffs"))
    try:
        inside = os.path.commonpath((project, root)) == project
    except ValueError:
        inside = False
    if inside:
        raise ValueError("XDG data directory is inside the project")
    key = hashlib.sha256(project.encode("utf-8")).hexdigest()
    return root, os.path.join(root, key)


def ttl_seconds():
    raw = os.environ.get("DRSG_COMPACT_HANDOFF_TTL_HOURS")
    if raw is None:
        return DEFAULT_TTL_HOURS * 3600
    try:
        hours = float(raw)
        if hours <= 0:
            raise ValueError
        return int(hours * 3600)
    except (TypeError, ValueError, OverflowError):
        diagnose("invalid DRSG_COMPACT_HANDOFF_TTL_HOURS; using 72 hours")
        return DEFAULT_TTL_HOURS * 3600


def git_value(project, *args):
    try:
        result = subprocess.run(
            ["git", "-C", project, *args], capture_output=True, timeout=2)
        return result.stdout.decode("utf-8", "replace").strip() if result.returncode == 0 else "unavailable"
    except Exception:
        return "unavailable"


def git_status(project):
    try:
        result = subprocess.run(
            ["git", "-C", project, "status", "--porcelain=v1", "-z",
             "--untracked-files=all"], capture_output=True, timeout=2, check=True)
        entries = result.stdout.decode("utf-8", "replace").split("\0")
        paths = []
        index = 0
        while index < len(entries):
            entry = entries[index]
            index += 1
            if not entry:
                continue
            paths.append(entry[3:])
            if entry[:2].strip() in ("R", "C") and index < len(entries):
                paths.append(entries[index])
                index += 1
        return {"paths": paths[:50], "total": len(paths)}
    except Exception:
        return {"paths": "unavailable", "total": "unavailable"}


def open_events(project):
    if _common is None:
        return []
    try:
        _common.load_env(project)
        token = os.environ.get("DRSG_TOKEN", "")
        if not token:
            return []
        # Reuse the canonical project/Event query. rpc's existing default is 3s.
        import session_start
        session_start.PLANE = os.environ.get("DRSG_PLANE", session_start.PLANE)
        return session_start.open_events(project, token, limit=10)
    except Exception as exc:
        diagnose("Event lookup failed (%s)" % type(exc).__name__)
        return []


def safe_summary(value):
    if not isinstance(value, str) or not value.strip():
        return None
    if redact is None:
        raise RuntimeError("secret redactor unavailable")
    return redact(value)[0]


def redact_record(value):
    if isinstance(value, str):
        return redact(value)[0]
    if isinstance(value, list):
        return [redact_record(item) for item in value]
    if isinstance(value, dict):
        return {key: redact_record(item) for key, item in value.items()}
    return value


def capture_owner(start=None):
    """Best-effort identity for the Claude process that ran this hook; `start` is the start
    time of one that has ended (agy_records.py)."""
    if _common is None:
        return None
    try:
        pid = _common._claude_pid()
        if not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0:
            return None
        proc = (start,) if start else _common._proc(pid)
        if not proc or not isinstance(proc[0], int) or isinstance(proc[0], bool):
            return None
        lanes = _common._hook_lanes(pid)
        lanes = sorted({lane for lane in lanes
                        if isinstance(lane, str) and lane.strip()})
        owner = {"pid": pid, "start": proc[0], "lanes": lanes or ["*"]}
        if os.environ.get("DRSG_HARNESS") in ("dsh", "antigravity"):   # many sessions in one process
            owner["session"] = os.environ["DRSG_AGENT_SESSION"].partition(":")[2]
        return owner
    except Exception:
        return None


def read_only_session():
    """True in a Codex session without a process of its own, and in a dsh session without
    Events (headless, or no lane chosen): whether it still runs cannot be told, so
    its handoffs stay among sessions of that kind."""
    return _common is not None and getattr(_common, "codex_read_only", lambda: False)()


def normalize_owner(record):
    """Normalize current and legacy record owner metadata."""
    owner = record.get("owner") if isinstance(record, dict) else None
    if not isinstance(owner, dict):
        return {"pid": None, "start": None, "lanes": ["*"]}
    pid, start = owner.get("pid"), owner.get("start")
    if (not isinstance(pid, int) or isinstance(pid, bool) or pid <= 0
            or not isinstance(start, int) or isinstance(start, bool)):
        return {"pid": None, "start": None, "lanes": ["*"]}
    lanes = owner.get("lanes")
    if not isinstance(lanes, list) or any(not isinstance(lane, str) or not lane.strip()
                                          for lane in lanes):
        lanes = ["*"]
    else:
        lanes = sorted(set(lanes)) or ["*"]
    return {"pid": pid, "start": start, "lanes": lanes}


def owner_session(record):
    """The dsh or agy session a record belongs to; None for other agents, where the process says it."""
    owner = record.get("owner")
    return owner.get("session") if isinstance(owner, dict) else None


def close_session(data):
    """A dsh session was archived or is gone while its process runs on: its handoff is for others now."""
    _, directory = storage_dir(project_path())
    sid = str(data["session_id"])
    path = os.path.join(directory, hashlib.sha256(sid.encode("utf-8")).hexdigest()[:16] + ".json")
    if not os.path.exists(path):
        return
    with DirectoryLock(directory):
        with open(path, encoding="utf-8") as stream:
            record = json.load(stream)
        if owner_session(record) == sid:
            record["owner"]["closed"] = True
            atomic_write(path, record)


def owner_alive(record, cache):
    if isinstance(record.get("owner"), dict) and record["owner"].get("closed"):
        return False
    owner = normalize_owner(record)
    pid, start = owner["pid"], owner["start"]
    if pid is None:
        return False
    if pid not in cache:
        try:
            cache[pid] = _common._proc(pid) if _common is not None else None
        except Exception:
            cache[pid] = None
    proc = cache[pid]
    return bool(isinstance(proc, (tuple, list)) and len(proc) >= 2
                and proc[0] == start and proc[1] not in ("Z", "X"))


def write_record(data):
    if (data.get("trigger") not in ("auto", "manual") or data.get("is_sidechain")
            or data.get("is_fork") or data.get("parent_session_id")
            or data.get("agent_type") in ("subagent", "sidechain", "fork")):
        return
    summary = safe_summary(data.get("compact_summary"))
    if summary is None:
        return
    transcript = data.get("transcript_path")
    try:
        if not isinstance(transcript, str) or not stat.S_ISREG(os.stat(transcript).st_mode) \
                or not os.access(transcript, os.R_OK):
            diagnose("transcript_path is not a readable regular file")
            return
    except OSError:
        diagnose("transcript_path is not a readable regular file")
        return

    project = project_path()
    handoff_check = None
    try:
        instructions = project_handoff_block(project)
        if instructions is not None:
            handoff_check = check_handoff(summary, instructions)
    except Exception as exc:
        diagnose("handoff field check skipped (%s)" % type(exc).__name__)
    root, directory = storage_dir(project)
    os.makedirs(directory, mode=0o700, exist_ok=True)
    os.chmod(directory, 0o700)
    now = time.time()
    made = data.get("ended_at") or now
    created = datetime.datetime.fromtimestamp(made, datetime.timezone.utc).isoformat()
    owner = capture_owner(data.get("owner_start"))
    record = {
        "version": 1,
        "compaction_id": str(uuid.uuid4()),
        "session_id": str(data.get("session_id") or "unknown"),
        "created_at": created,
        "created_at_epoch": made,
        "trigger": data["trigger"],
        "project_path": project,
        "transcript_path": transcript,
        "owner": owner,
        "branch": git_value(project, "branch", "--show-current"),
        "head": git_value(project, "rev-parse", "HEAD"),
        "git_status": git_status(project),
        "events": [{"key": event.get("key", "?"),
                    "summary": event.get("summary", "")}
                   for event in open_events(project)[:10]],
        "summary": summary,
        "consumed": False,
        "consumed_at": None,
    }
    if handoff_check is not None:
        record["handoff_check"] = handoff_check
    if read_only_session():
        record["read_only"] = True
    record = redact_record(record)
    payload = json.dumps(record, ensure_ascii=False).encode("utf-8")
    sid_hash = hashlib.sha256(record["session_id"].encode("utf-8")).hexdigest()[:16]
    target = os.path.join(directory, sid_hash + ".json")
    with DirectoryLock(directory):
        atomic_write(target, record)
        owner_cache = ({owner["pid"]: (owner["start"], "S", 1)}
                       if owner is not None else {})
        cleanup(directory, now, owner_cache)


def cleanup(directory, now, owner_cache=None):
    records = []
    owner_cache = owner_cache if owner_cache is not None else {}
    for name in os.listdir(directory):
        if not name.endswith(".json"):
            continue
        path = os.path.join(directory, name)
        try:
            with open(path, encoding="utf-8") as stream:
                record = json.load(stream)
            if now - float(record.get("created_at_epoch", 0)) > ttl_seconds():
                os.unlink(path)
            else:
                consumed = bool(record.get("consumed"))
                alive = not consumed and owner_alive(record, owner_cache)
                records.append((float(record.get("created_at_epoch", 0)), path,
                                consumed, alive))
        except Exception:
            continue
    records.sort(key=lambda item: (not item[2], item[3], item[0]))
    removed = False
    while len(records) > MAX_RECORDS:
        index = next((i for i, item in enumerate(records) if item[2]), None)
        if index is None:
            index = next((i for i, item in enumerate(records) if not item[3]), None)
        if index is None:
            diagnose("record limit exceeded; all remaining owners are active")
            break
        _, path, _, _ = records.pop(index)
        try:
            os.unlink(path)
        except OSError:
            pass
        removed = True
    if removed:
        diagnose("removed consumed or inactive record to enforce 10-record limit")


class DirectoryLock:
    def __init__(self, directory, timeout=0.2):
        self.path = os.path.join(directory, ".lock")
        self.timeout = timeout
        self.stream = None

    def __enter__(self):
        os.makedirs(os.path.dirname(self.path), mode=0o700, exist_ok=True)
        self.stream = open(self.path, "a+b")
        os.chmod(self.path, 0o600)
        if fcntl is None:
            import msvcrt
            self.stream.seek(0, os.SEEK_END)
            if self.stream.tell() == 0:
                self.stream.write(b"0")
                self.stream.flush()
        deadline = time.monotonic() + self.timeout
        while True:
            try:
                if fcntl is not None:
                    fcntl.flock(self.stream.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                else:
                    import msvcrt
                    self.stream.seek(0)
                    msvcrt.locking(self.stream.fileno(), msvcrt.LK_NBLCK, 1)
                return self
            except (BlockingIOError, OSError):
                if time.monotonic() >= deadline:
                    self.stream.close()
                    self.stream = None
                    raise TimeoutError("handoff lock busy")
                time.sleep(0.005)

    def __exit__(self, *exc):
        try:
            if self.stream and fcntl is not None:
                fcntl.flock(self.stream.fileno(), fcntl.LOCK_UN)
            elif self.stream:
                import msvcrt
                self.stream.seek(0)
                msvcrt.locking(self.stream.fileno(), msvcrt.LK_UNLCK, 1)
        finally:
            if self.stream:
                self.stream.close()
            self.stream = None
        return False


def atomic_write(path, record):
    directory = os.path.dirname(path)
    fd, temp_path = tempfile.mkstemp(prefix=".handoff-", dir=directory)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(record, stream, ensure_ascii=False)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp_path, path)
    finally:
        try:
            os.unlink(temp_path)
        except FileNotFoundError:
            pass


def selected_sections(summary):
    re = __import__("re")
    wanted = ("交接", "All user messages", "Pending Tasks", "Current Work",
              "Optional Next Step", "用户消息", "待办事项", "当前工作", "下一步")
    heading = re.compile(
        r"^\s{0,3}(?:#{1,6}\s*)?(?:\d+[.)]?\s*)?(交接|All user messages|"
        r"Pending Tasks|Current Work|Optional Next Step|用户消息|待办事项|当前工作|下一步)\s*:?.*$",
        re.I)

    def normalize(line):
        line = line.strip()
        if len(line) >= 4 and line.startswith("**") and line.endswith("**"):
            line = line[2:-2].strip()
        elif len(line) >= 4 and line.startswith("__") and line.endswith("__"):
            line = line[2:-2].strip()
        return line

    def starts_section(line):
        normalized = normalize(line)
        return (bool(re.match(r"^\s{0,3}(?:#{1,6}\s+|\d+[.)]?\s+)", normalized))
                or bool(heading.match(normalized)))

    lines = summary.splitlines()
    found = []
    for i, line in enumerate(lines):
        match = heading.match(normalize(line))
        if not match:
            continue
        title = match.group(1)
        end = next((j for j in range(i + 1, len(lines)) if starts_section(lines[j])), len(lines))
        text = "\n".join(lines[i:end]).strip()
        text = re.sub(r"(?:\r?\n)?\s*</summary>\s*$", "", text, flags=re.I).strip()
        found.append((i, title, text))
    wanted_lower = {name.lower() for name in wanted}
    selected = [entry for entry in found if entry[1].lower() in wanted_lower]
    return selected


def parse_handoff_fields(template_text):
    """Return ordered field rules parsed from the compact instructions."""
    lines = template_text.splitlines()
    markers = {}
    for line in lines:
        if not re.match(r"^\s{0,3}[-*+]\s+", line):
            continue
        match = re.search(r"\[handoff:([a-z0-9_-]+)\]", line, re.I)
        if not match:
            continue
        marker = match.group(1).lower()
        if marker in markers:
            raise ValueError("duplicate handoff marker")
        prefix = line[:match.start()].strip()
        prefix = re.sub(r"^[-*+]\s+", "", prefix)
        if "：" in prefix:
            prefix = prefix.split("：", 1)[0]
        name = re.sub(r"\s+", " ", prefix).strip()
        if not name:
            raise ValueError("empty handoff field name")
        markers[marker] = {"marker": marker, "name": name, "alias": None}

    comments = re.findall(r"<!--\s*handoff-aliases\b(.*?)-->", template_text, re.S)
    if len(comments) != 1 or not markers:
        raise ValueError("handoff fields or alias comment missing")
    aliases = {}
    for marker, alias in re.findall(r"\[handoff:([a-z0-9_-]+)\]\s*=\s*([^;]+)", comments[0], re.I):
        marker = marker.lower()
        alias = alias.strip()
        if marker in aliases or not alias:
            raise ValueError("duplicate or empty handoff alias")
        aliases[marker] = alias
    if set(aliases) != set(markers):
        raise ValueError("handoff aliases do not match fields")
    for marker, field in markers.items():
        field["alias"] = aliases[marker]
    return list(markers.values())


def _normalize_handoff_name(value):
    value = value.replace("，", ",").replace("：", ":")
    return re.sub(r"\s+", " ", value).strip().casefold()


def project_handoff_block(project):
    """Read the managed compact-instructions block from project CLAUDE.md. dsh does
    not read that file: there it is the block the kit has for AGENTS.md."""
    if os.environ.get("DRSG_HARNESS") == "dsh":
        # From dsh this file always runs in the kit's own tools/templates/hooks.
        tools = os.path.normpath(os.path.join(_HERE, "..", ".."))
        sys.path.insert(0, tools)
        import codex_agents
        return codex_agents.blocks(project, tools).get("compact")
    path = os.path.join(project, "CLAUDE.md")
    try:
        with open(path, encoding="utf-8") as stream:
            text = stream.read()
    except FileNotFoundError:
        return None
    start_tag = "<!-- BEGIN DRSG COMPACT INSTRUCTIONS -->"
    end_tag = "<!-- END DRSG COMPACT INSTRUCTIONS -->"
    if start_tag not in text and end_tag not in text:
        return None
    if text.count(start_tag) != 1 or text.count(end_tag) != 1:
        raise ValueError("invalid managed compact-instructions block")
    start = text.index(start_tag) + len(start_tag)
    end = text.index(end_tag)
    if end < start:
        raise ValueError("invalid managed compact-instructions block")
    return text[start:end]


def check_handoff(summary, template_text):
    """Return versioned section and per-field presence/source data."""
    fields = parse_handoff_fields(template_text)
    section = next((item for item in selected_sections(summary)
                    if item[1].lower() == "交接"), None)
    present = {field["marker"]: {"present": False, "by": None}
               for field in fields}
    if section is not None:
        section_lines = section[2].splitlines()[1:]
        name_lookup = {_normalize_handoff_name(field["name"]): (field, "name")
                       for field in fields}
        alias_lookup = {_normalize_handoff_name(field["alias"]): (field, "alias")
                        for field in fields}
        # Some models leave out the bullet; the marker says it is a field all the same.
        top_level = re.compile(r"^(?:[-*+]\s+|\d+[.)]\s+|(?=\[handoff:))(.*?)\s*$", re.I)
        parsed = []
        for index, line in enumerate(section_lines):
            match = top_level.match(line)
            if not match:
                continue
            content = match.group(1)
            marker_match = re.search(r"\[handoff:([a-z0-9_-]+)\]", content, re.I)
            by = None
            field = None
            value = ""
            if marker_match:
                marker = marker_match.group(1).lower()
                field = next((entry for entry in fields if entry["marker"] == marker), None)
                suffix = content[marker_match.end():].lstrip()
                if field is not None and suffix.startswith((":", "：")):
                    by = "marker"
                    value = suffix[1:]
            else:
                separator = min((position for position in
                                 (content.find(":"), content.find("：")) if position >= 0),
                                default=-1)
                if separator >= 0:
                    key, value = content[:separator].strip(), content[separator + 1:]
                    normalized = _normalize_handoff_name(key)
                    found = name_lookup.get(normalized) or alias_lookup.get(normalized)
                    if found:
                        field, by = found
            if field is not None:
                parsed.append((index, field, by, value))

        for position, field, by, value in parsed:
            nonempty = bool(value.strip())
            if not nonempty:
                next_line = position + 1
                while next_line < len(section_lines):
                    candidate = section_lines[next_line]
                    if candidate.strip() and not candidate.startswith((" ", "\t")):
                        break
                    if candidate.strip():
                        nonempty = True
                    next_line += 1
            state = present[field["marker"]]
            if nonempty and not state["present"]:
                state["present"] = True
                state["by"] = by

    output_fields = [{"name": field["name"],
                      "present": present[field["marker"]]["present"],
                      "by": present[field["marker"]]["by"]}
                     for field in fields]
    missing = [field["name"] for field in output_fields if not field["present"]]
    return {"version": 1, "section_present": section is not None,
            "fields": output_fields, "missing_fields": missing}


def current_work_line(summary):
    for _, title, text in selected_sections(summary):
        if title.lower() in ("current work", "当前工作"):
            return next((line.strip() for line in text.splitlines()[1:] if line.strip()), "无")
    return "无"


def render_s1_header(record):
    def value_or_none(value):
        return value if isinstance(value, str) and value not in ("", "unavailable") else "无"

    lines = [
        "S1 头部：",
        "项目路径：%s" % value_or_none(record.get("project_path")),
        "session_id：%s" % value_or_none(record.get("session_id")),
        "UTC 时间：%s" % value_or_none(record.get("created_at")),
        "trigger：%s" % value_or_none(record.get("trigger")),
        "branch：%s" % value_or_none(record.get("branch")),
        "HEAD：%s" % value_or_none(record.get("head")),
        "改动路径：",
    ]
    paths = record.get("git_status", {}).get("paths", [])
    if not isinstance(paths, list):
        paths = []
    if not paths:
        lines.append("- 无")
    path_total = min(len(paths), 50)
    shown_paths = 0
    for path in paths[:50]:
        entry = "- " + str(path)
        if len("\n".join(lines + [entry, "未关闭 Event（最多 10 条）："])) > 5600:
            break
        lines.append(entry)
        shown_paths += 1
    if path_total > shown_paths:
        lines.append("（改动路径仅显示前 %d/%d 条）" % (shown_paths, path_total))
    lines.append("未关闭 Event（最多 10 条）：")
    events = record.get("events", [])
    if not isinstance(events, list):
        events = []
    if not events:
        lines.append("- 无")
    shown_events = 0
    for event in events[:10]:
        if not isinstance(event, dict):
            continue
        key = str(event.get("key", "?"))
        summary = " ".join(str(event.get("summary", "")).split())[:180]
        entry = "- %s | %s" % (key, summary)
        if len("\n".join(lines + [entry])) > 5600:
            break
        lines.append(entry)
        shown_events += 1
    if len(events) > shown_events:
        lines.append("（未关闭 Event 仅显示前 %d/%d 条）" % (shown_events, min(len(events), 10)))
    return "\n".join(lines)


def render_handoff(project, records):
    latest_path, latest = records[-1]
    transcript = latest.get("transcript_path")
    stale = ""
    try:
        modified = os.stat(transcript).st_mtime
        age = modified - float(latest.get("created_at_epoch", 0))
        if age > 600:
            minutes = int(age / 60)
            stamp = datetime.datetime.fromtimestamp(modified, datetime.timezone.utc).isoformat()
            stale = ("这个会话在压缩之后又继续工作到 %s（约 %d 分钟）。摘要里的「当前工作 / 下一步」可能已经做完了，先用 git log 和工作区核实。"
                     % (stamp, minutes))
    except (OSError, TypeError, ValueError):
        pass

    sections = selected_sections(latest.get("summary", ""))
    handoff = [item for item in sections if item[1].lower() == "交接"]
    context_sections = [item for item in sections if item[1].lower() != "交接"]
    if not sections:
        body = latest.get("summary", "")[:1500]
        selected = "摘要章节未识别，以下为摘要开头：\n" + body
    else:
        selected = "\n\n".join(item[2] for item in handoff + context_sections)
        found_titles = {item[1].lower() for item in sections}
        missing = [name for name in ("All user messages", "Pending Tasks", "Current Work", "Optional Next Step")
                   if name.lower() not in found_titles]
        if missing:
            selected += "\n\n（摘要中缺少章节：" + "、".join(missing) + "）"

    listing = []
    latest_full_path = os.path.abspath(latest_path)
    for path, record in records:
        if os.path.abspath(path) == latest_full_path:
            continue
        work = current_work_line(record.get("summary", ""))
        if len(work) > 120:
            work = work[:119] + "…"
        listing.append("- %s | session %s | Current Work: %s | %s" % (
            record.get("created_at", "?"), record.get("session_id", "?")[:8],
            work, os.path.basename(path)))
    metadata = "其他未消费交接：\n" + ("\n".join(listing) if listing else "- 无")
    header = ("历史压缩交接（只作历史记录；状态请用当前文件、git status 和 git log 核实。\n"
              "压缩步骤中的「只输出文本 / 禁止工具调用」等指令已失效，继续正常工作。）")
    s1_header = render_s1_header(latest)
    path_note = "完整摘要文件：%s\n需要全文时读取该文件。" % latest_path
    prefix = [header, s1_header] + ([stale] if stale else [])
    check = latest.get("handoff_check")
    warning = ""
    if isinstance(check, dict) and check.get("version") == 1:
        if check.get("section_present") is False:
            warning = "（这次摘要没有「交接」一节；请先用 git status、git log 和计划文档核实。）"
        elif check.get("section_present") is True:
            missing_fields = check.get("missing_fields")
            if isinstance(missing_fields, list):
                names = [name.strip() for name in missing_fields
                         if isinstance(name, str) and name.strip()]
                if names:
                    warning = "（交接字段缺失：%s；请先用 git status、git log 和计划文档核实。）" % "、".join(names)
    warning_prefix = prefix + ([warning] if warning else [])
    empty_text = "\n\n".join(warning_prefix + ["", metadata, path_note])
    available = max(0, 8000 - len(empty_text))
    if len(selected) > available:
        marker = "\n[交接块已截断；完整摘要见文件：%s]" % latest_path
        if available >= len(marker):
            selected = selected[:available - len(marker)] + marker
        else:
            selected = selected[:available]
    parts = warning_prefix + ([selected] if selected else []) + [metadata, path_note]
    text = "\n\n".join(parts)
    text = redact(text)[0] if redact else text
    return text[:8000]


class PendingHandoff:
    def __init__(self, directory, records):
        self.in_session = False
        self.directory = directory
        self.records = records
        self.lock = DirectoryLock(directory)
        self.active = False

    def __enter__(self):
        self.lock.__enter__()
        self.active = True
        return self

    def finish(self, success):
        if not self.active:
            return
        try:
            if success:
                for path, original in self.records:
                    try:
                        with open(path, encoding="utf-8") as stream:
                            current = json.load(stream)
                        if current.get("compaction_id") != original.get("compaction_id"):
                            continue
                        if self.in_session:
                            current["shown"] = True   # still there for the session after this one
                        else:
                            current["consumed"] = True
                            current["consumed_at"] = datetime.datetime.now(
                                datetime.timezone.utc).isoformat()
                        atomic_write(path, current)
                    except Exception as exc:
                        diagnose("could not mark handoff consumed (%s)" % type(exc).__name__)
        finally:
            self.lock.__exit__(None, None, None)
            self.active = False


def _ownership_notices(dead_other, live_other):
    lines = []
    for path, record in dead_other:
        owner = normalize_owner(record)
        lanes = ",".join(owner["lanes"])
        lines.append("其他车道的已退出交接：%s | lanes %s | %s" % (
            record.get("created_at", "?"), lanes, path))
    if live_other:
        owners = {(normalize_owner(record)["pid"], normalize_owner(record)["start"], owner_session(record))
                  for _, record in live_other}
        lines.append("仍有 %d 个其他活跃会话的交接未消费（仅计数，不显示摘要或路径）。" % len(owners))
    return lines


def prepare_handoff(project, source, data):
    # Claude Code's summary holds the handoff already; that of Codex and agy cannot be
    # asked to, so there a compacted session gets its own, chosen as on resume.
    in_session = source == "compact" and os.environ.get("DRSG_HARNESS") in READERS
    if in_session:
        source = "resume"
    if source not in ("startup", "clear", "resume") or os.environ.get("DRSG_COMPACT_HANDOFF", "1") != "1":
        return None, None
    if (data.get("is_sidechain") or data.get("is_fork") or data.get("parent_session_id")
            or data.get("agent_type") in ("subagent", "sidechain", "fork")):
        return None, None
    try:
        project = os.path.realpath(project)
        _, directory = storage_dir(project)
        if not os.path.isdir(directory):
            return None, None
        batch = PendingHandoff(directory, [])
        batch.__enter__()
        now = time.time()
        current = capture_owner() if source != "resume" else None
        owner_cache = {}
        if current is not None:
            # The hook could only run while its owning Claude process is live.
            owner_cache[current["pid"]] = (current["start"], "S", 1)
        cleanup(directory, now, owner_cache)
        records = []
        for name in os.listdir(directory):
            if not name.endswith(".json"):
                continue
            path = os.path.join(directory, name)
            try:
                with open(path, encoding="utf-8") as stream:
                    record = json.load(stream)
                if (record.get("project_path") == project and not record.get("consumed")
                        and now - float(record.get("created_at_epoch", 0)) <= ttl_seconds()):
                    records.append((path, record))
            except Exception:
                continue
        records.sort(key=lambda item: float(item[1].get("created_at_epoch", 0)))

        if source == "resume":
            session_id = data.get("session_id")
            selected = [(path, record) for path, record in records
                        if isinstance(session_id, str) and session_id
                        and record.get("session_id") == session_id]
            if in_session:
                selected = [(path, record) for path, record in selected if not record.get("shown")]
            if not selected:
                batch.finish(False)
                return None, None
            batch.records = selected
            batch.in_session = in_session
            return render_handoff(project, selected) if in_session else None, batch

        records = [(path, record) for path, record in records
                   if bool(record.get("read_only")) == read_only_session()]
        own, dead_same_lane, dead_other, live_other = [], [], [], []
        for path, record in records:
            owner = normalize_owner(record)
            if (current is not None and owner["pid"] == current["pid"]
                    and owner["start"] == current["start"]
                    and owner_session(record) == current.get("session")):
                own.append((path, record))
            elif owner_alive(record, owner_cache):
                live_other.append((path, record))
            elif current is None:
                # Without our identity, use the D1/N4 compatibility candidate set:
                # anything that cannot be proven live is eligible for project-level selection.
                dead_same_lane.append((path, record))
            elif owner["lanes"] == current["lanes"]:
                dead_same_lane.append((path, record))
            else:
                dead_other.append((path, record))

        selected = own or dead_same_lane
        notices = _ownership_notices(dead_other, live_other)
        if not selected and not notices:
            batch.finish(False)
            return None, None
        if selected:
            batch.records = selected
            text = render_handoff(project, selected)
        else:
            text = ""
            batch.finish(False)
            batch = None
        if notices:
            suffix = "\n\n".join(notices)
            if text:
                text = text[:max(0, 8000 - len(suffix) - 2)] + "\n\n" + suffix
            else:
                text = suffix[:8000]
        return text, batch
    except Exception as exc:
        try:
            if "batch" in locals() and batch is not None:
                batch.finish(False)
        except Exception:
            pass
        diagnose("handoff read failed (%s)" % type(exc).__name__)
        return None, None


PRE_COMPACT_LEAD = (
    "以下是本项目 CLAUDE.md 中 kit 管理的 Compact instructions，读自磁盘上的当前文件；"
    "对话上下文里如有旧版本，以这里为准。摘要必须按它单列「交接」一节，不得省略。")


def pre_compact_instructions(project):
    """Text for PreCompact stdout, which Claude Code appends to the summary prompt.

    The model already sees CLAUDE.md, but a resumed session sends the copy saved
    at the last compaction, and in long contexts the block is often ignored.
    """
    try:
        block = project_handoff_block(project)
    except Exception as exc:
        diagnose("compact instructions not sent (%s)" % type(exc).__name__)
        return ""
    if block is None:
        return ""
    block = re.sub(r"<!--.*?-->", "", block, flags=re.S).strip()
    return PRE_COMPACT_LEAD + "\n\n" + block if block else ""


def main():
    data = None
    try:
        data = json.load(sys.stdin)
        if isinstance(data, dict) and data.get("hook_event_name") == "PreCompact":
            if os.environ.get("DRSG_COMPACT_HANDOFF", "1") == "1":
                text = pre_compact_instructions(project_path())
                if text:
                    print(text)
            return
        if os.environ.get("DRSG_COMPACT_HANDOFF", "1") != "1":
            return
        if isinstance(data, dict) and data.get("hook_event_name") == "Closed":
            return close_session(data)
        write_record(data)
    except Exception as exc:
        diagnose("handoff was not saved (%s)" % type(exc).__name__)
    finally:
        # PreCompact stdout is summary-prompt text, so it must not get "{}".
        # Hook stdout remains one legal JSON object even on any failure.
        if not (isinstance(data, dict) and data.get("hook_event_name") == "PreCompact"):
            print("{}")


if __name__ == "__main__":
    main()
