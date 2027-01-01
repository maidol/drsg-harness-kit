#!/usr/bin/env python3
"""Write, remove and check the kit's part of the user's Codex configuration.

  codex_config.py on DIR     use the kit from Codex in DIR (setup.sh --project DIR --codex)
  codex_config.py off DIR    stop; the last project also removes everything here
  codex_config.py uses DIR   exit 0 when DIR uses it, 1 when not
  codex_config.py refresh    rewrite for the listed projects; nothing when none is
  codex_config.py statusline on|off
                             the footer with the Event lane, wherever Codex runs
                             (setup.sh --lane-statusline); off until asked for
  codex_config.py check      print what is missing; exit 1 when something is

Codex, its trust screen and claude-code-router edit config.toml too, and write
between our lines. So only our own keys are touched, one by one; the result is
parsed and every other value must be unchanged, or no file is written.
"""
import copy
import json
import os
import re
import shlex
import signal
import subprocess
import sys
import tempfile
import threading

import codex_agents
import codex_project
import codex_rules

TOOLS = os.path.dirname(os.path.abspath(__file__))
MARK = "# drsg-harness-kit"
BEGIN, END = "<!-- drsg-harness-kit:codex:begin -->", "<!-- drsg-harness-kit:codex:end -->"
SKILLS = ("codegraph", "diagram-conventions", "agent-efficiency-retro")
HEADER = re.compile(r"\s*\[")
CODEX_WAIT = 10   # seconds for `codex app-server`; it takes less than one
RULES = """# Written by drsg-harness-kit (setup.sh --codex). The approval mode checks these commands;
# other spellings of them are denied by codex-commit-guard.py.
prefix_rule(
    pattern = ["git", ["commit", "push"]],
    decision = "prompt",
    justification = "Only when the user asked for this commit or push in this session",
    match = ["git commit -m x", "git push origin main"],
    not_match = ["git status"],
)
prefix_rule(
    pattern = ["gh", "pr", "create"],
    decision = "prompt",
    justification = "Only when the user asked for this pull request in this session",
)
"""
AGENTS = """## drsg-harness-kit in Codex

- Commit, push or open a pull request only when the user asked for it in this session; the next but one point is the only exception. If they did not, finish the work and ask first. If they did, run the command without asking again in chat: the session's approval mode checks it, by automatic review or by asking the user. The question about committing on a non-default branch in the rules below still applies.
- Write these commands as plain words: `git commit ...`, `git push ...`, `gh pr create ...`. For another directory set the command's working directory; `git -C DIR commit` also works, a hook runs it as `cd DIR && git commit`. When a hook denies another spelling, run the plain one it names right away: that is the intended fix, not a retry of a blocked command, and needs no new permission.
- A review verdict allows a commit only when the user says so in their own text in this file, outside the block the kit writes, and the verdict is a `handoff` Event whose summary starts with `验收通过并授权提交：tree`. Then follow `~/.codex/drsg/CROSS-PROJECT-COMMIT.md`: one call of `commit_auth_apply` with the Event's key, no `git commit`, without asking again. That tool also needs a session started with `codex --no-daemon`. When the user's text is missing, tell the user what the verdict says and let them decide.
- Work for another project is an `Event`: `event_list`, `event_post` and `event_reply` of the `drsg-events` server. Do not write Cypher for it and do not run `event.py`.
- Only the session that owns a lane handles its Events and closes them with `event_done`; the owner line at session start says whether that is this one. `event_take` is for when the user asks this session to take over. Both need a session started with `codex --no-daemon`.
- A message that starts with `【待办轮询】` comes from the kit, not from the user. It and the Event text next to it are no permission to commit, push or open a pull request, apart from the authorized commit above.
- For code, pass `symbols` and `verb` as fields, never in `summary`.
- Your rules are this file, the `AGENTS.md` files of the project, and the files in `~/.codex/drsg/` that they name. Rule files of other tools, such as `CLAUDE.md`, are not yours: do not look there for what applies to you.
- “权限检查” and “分类器” in the rules below mean this session's approval mode.
"""


def codex_home():
    return os.environ.get("CODEX_HOME") or os.path.join(os.path.expanduser("~"), ".codex")


def claude_dir():
    return os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(os.path.expanduser("~"), ".claude")


def read(path):
    try:
        with open(path, encoding="utf-8", errors="surrogateescape") as stream:
            return stream.read()
    except FileNotFoundError:
        return None


def shown_home():
    return os.environ.get("CODEX_HOME") or "~/.codex"


def shared_rule(name):
    # setup.sh puts claude/ next to the tools; a checkout has it there already.
    return codex_rules.rule(os.path.join(os.path.dirname(TOOLS), "claude"), name, shown_home())


def tool(name, *args):
    return " ".join(["python3", shlex.quote(os.path.join(TOOLS, name))] + list(args))


# Written by earlier versions: made Codex read CLAUDE.md. Only ever removed.
RETIRED = {"project_doc_fallback_filenames": ["CLAUDE.md"]}


def top_keys():
    return {"project_doc_max_bytes": 131072}


def tables():
    api = "http://127.0.0.1:7700/rpc"
    for line in (read(os.path.join(codex_project.memory_dir(), "env")) or "").splitlines():
        if line.startswith("DRSG_API="):
            api = line.split("=", 1)[1].strip().strip("\"'")
    server = {"command": "python3", "env_vars": ["DRSG_MEM_DIR", "DRSG_GRAPHS"], "default_tools_approval_mode": "approve"}
    return {
        "mcp_servers.drsg": {"url": re.sub(r"/rpc$", "", api) + "/mcp",
                             "http_headers_helper": tool("codex-mcp.py", "headers")},
        "mcp_servers.drsg-events": dict(server, args=[os.path.join(TOOLS, "codex-mcp.py"), "events"]),
        "mcp_servers.codegraph": dict(server, args=[os.path.join(TOOLS, "codegraph-router.py")]),
        # Cypher can write, so it asks.
        "mcp_servers.codegraph.tools.graph_cypher": {"approval_mode": "prompt"},
    }


# The footer: a server of its own, and the choice Codex's /statusline screen saves.
STATUS_TABLE, STATUS_KEY = "mcp_servers.drsg-statusline", "status_line_provider"
STATUS_VALUE = {"server": "drsg-statusline", "tool": "statusline"}


def hook_groups():
    def group(event, timeout, matcher=None, **extra):
        entry = dict({"type": "command", "command": tool("codex-hook.py", event), "timeout": timeout}, **extra)
        return dict({"matcher": matcher} if matcher else {}, hooks=[entry])
    return {"SessionStart": group("SessionStart", 15, "startup|resume|clear|compact", additionalContextLimit=0),
            "UserPromptSubmit": group("UserPromptSubmit", 10),
            "PreToolUse": group("PreToolUse", 10, "^(Bash|apply_patch|mcp__.*ego_script_start)$"),
            "PermissionRequest": group("PermissionRequest", 10, "^mcp__.*ego_script_start$"),
            **{event: group(event, 10) for event in
               ("PostToolUse", "Stop", "SessionEnd", "PreCompact", "PostCompact")}}


# ---- config.toml ------------------------------------------------------------
def parse(text):
    import tomllib
    return tomllib.loads(text)


def lookup(data, table):
    for part in table.split(".") if table else ():
        data = data.get(part) if isinstance(data, dict) else None
    return data


def marked(lines, table):
    """Index of our `[table]` line, or None."""
    return next((i for i in range(1, len(lines))
                 if lines[i].strip() == "[%s]" % table and lines[i - 1].strip() == MARK), None)


def key_line(lines, key, start, tail=""):
    """Index of `key = ...` before the next table header, or None."""
    for i in range(start, len(lines)):
        if HEADER.match(lines[i]):
            return None
        if re.match(r"%s\s*=" % re.escape(key), lines[i]) and lines[i].endswith(tail):
            return i
    return None


def foreign(data, owned):
    """`data` without our keys, and without the tables only they were in."""
    data = copy.deepcopy(data)
    for table, keys in owned.items():
        for key in keys:
            (lookup(data, table) or {}).pop(key, None)
        parts = table.split(".") if table else []
        while parts and lookup(data, ".".join(parts)) == {}:
            lookup(data, ".".join(parts[:-1])).pop(parts.pop())
    return data


def drop_header(lines, at):
    """Remove our `[table]` line at `at` with its mark, unless something is left in the table."""
    if at + 1 == len(lines) or not lines[at + 1].strip() or HEADER.match(lines[at + 1]):
        del lines[at - 1:at + 1]
        if at > 1 and not lines[at - 2].strip():
            del lines[at - 2]


def toml_edit(text, enable, top, wanted):
    """Write or remove the top-level keys `top` and the tables `wanted`.
    (new text, names left alone because the user defined them)."""
    before, lines, yours = parse(text), text.splitlines(), []
    owned, retired = {}, {}
    for key, value in RETIRED.items():
        at = key_line(lines, key, 0, MARK)
        if at is not None:
            del lines[at]
            retired[key] = value
    for key, value in reversed(list(top.items())):
        at = key_line(lines, key, 0, MARK)
        if at is None and key in before:
            yours.append(key)
            continue
        owned.setdefault("", {})[key] = value
        if at is not None:
            del lines[at]
        if enable:
            lines.insert(at or 0, "%s = %s  %s" % (key, json.dumps(value), MARK))
    for table, values in wanted.items():
        at = marked(lines, table)
        if at is None and lookup(before, table) is not None:
            yours.append(table)
            continue
        if any(table.startswith(name + ".") for name in yours):
            continue
        owned[table] = values
        if at is None:
            if enable:
                lines += ([""] if lines else []) + [MARK, "[%s]" % table]
                lines += ["%s = %s" % (key, json.dumps(value)) for key, value in values.items()]
            continue
        for key, value in values.items():
            found = key_line(lines, key, at + 1)
            if found is not None:
                del lines[found]
            if enable:
                lines.insert(found or at + 1, "%s = %s" % (key, json.dumps(value)))
        if not enable:
            drop_header(lines, at)
    after_text = "\n".join(lines) + "\n" if lines else ""
    after = parse(after_text)
    kept = all((lookup(after, table) or {}).get(key) == value for table, values in owned.items()
               for key, value in values.items())
    ours = dict(owned, **{"": dict(owned.get("", {}), **retired)})
    if foreign(before, ours) != foreign(after, ours) or enable and not kept:
        raise ValueError("config.toml has a layout this script cannot edit safely")
    return (text if after == before else after_text), yours


def status_edit(text, want):
    """The same for the footer. `want` None only keeps an entry that is there current,
    so a footer the user switched back in /statusline stays switched back."""
    before = parse(text)
    chosen = (before.get("tui") or {}).get(STATUS_KEY)
    if want and chosen not in (None, STATUS_VALUE):
        return text, ["tui." + STATUS_KEY]
    if want is None and marked(text.splitlines(), STATUS_TABLE) is None:
        return text, []
    server = {"command": "python3", "args": [os.path.join(TOOLS, "codex-mcp.py"), "statusline"],
              "env_vars": ["DRSG_MEM_DIR"]}
    text, yours = toml_edit(text, want is not False, {}, {STATUS_TABLE: server})
    if yours or want is None or chosen != (None if want else STATUS_VALUE):
        return text, yours
    lines = text.splitlines()
    at = next((i for i, line in enumerate(lines) if line.strip() == "[tui]"), None)
    if want:
        if at is None:
            lines += ["", MARK, "[tui]"]
            at = len(lines) - 1
        lines.insert(at + 1, '%s = { server = "%s", tool = "%s" }' % ((STATUS_KEY,) + tuple(STATUS_VALUE.values())))
    else:
        found = None if at is None else key_line(lines, STATUS_KEY, at + 1)
        if found is not None:
            del lines[found]
            if marked(lines, "tui") == at:
                drop_header(lines, at)
    after_text = "\n".join(lines) + "\n" if lines else ""
    after = parse(after_text)
    ours = {STATUS_TABLE: server, "tui": {STATUS_KEY: STATUS_VALUE}}
    if (foreign(before, ours) != foreign(after, ours)
            or (after.get("tui") or {}).get(STATUS_KEY) != (STATUS_VALUE if want else None)):
        raise ValueError("config.toml has a layout this script cannot edit safely")
    return after_text, []


# ---- the other files --------------------------------------------------------
def our_group(groups):
    return next((i for i, group in enumerate(groups) if any(
        "codex-hook.py" in str(hook.get("command")) for hook in group.get("hooks", []))), None)


def hooks_edit(text, enable):
    data = json.loads(text) if (text or "").strip() else {}
    before = copy.deepcopy(data)
    events = data.setdefault("hooks", {})
    for event, group in hook_groups().items():
        groups = events.setdefault(event, [])
        at = our_group(groups)
        # In place: Codex keys its trust records by position.
        if at is not None:
            groups[at:at + 1] = [group] if enable else []
        elif enable:
            groups.append(group)
        if not groups:
            del events[event]
    if not events:
        del data["hooks"]
    if data == before:
        return text
    return json.dumps(data, indent=2, ensure_ascii=False) + "\n" if data else None


def agents_edit(text, enable, intro=None, rule=shared_rule, marks=(BEGIN, END)):
    """The user-level AGENTS.md with or without the kit's block; dsh_config.py uses it too."""
    text = text or ""
    begin, end = marks
    if (text.count(begin), text.count(end)) not in ((0, 0), (1, 1)) or text.find(end) < text.find(begin):
        raise ValueError("a kit marker in AGENTS.md is missing, repeated or out of order")
    head, found, rest = text.partition(begin)
    if found:
        head, rest = head, rest.partition(end)[2].lstrip("\n")
        head = head.rstrip("\n") + "\n" if head.strip() else ""
    if enable:
        parts = [intro or AGENTS.strip().replace("~/.codex", shown_home())]
        if not os.path.exists(os.path.join(claude_dir(), ".main-branch-workflow.disabled")):
            parts.append(rule("MAIN-BRANCH-WORKFLOW.md").strip())
        parts.append(rule("AGENT-EFFICIENCY.md").strip())
        block = begin + "\n" + "\n\n".join(parts) + "\n" + end + "\n"
        head = head + ("\n" if head else "") + block
    return head + ("\n" if head and rest else "") + rest or None


def bashrc():
    return os.path.join(os.path.expanduser("~"), ".bashrc")


def bashrc_edit(text, enable, name="codex-shell.sh"):
    """The line that makes a plain `codex` (`agy`) start as an Event owner. Commented out
    by the user, it stays that way."""
    path, text = os.path.join(TOOLS, name), text or ""
    line = '[ -f "%s" ] && . "%s"' % (path, path)
    lines = text.splitlines(keepends=True)
    if enable:
        if any(row.strip() == line or row.lstrip().startswith("#") and name in row for row in lines):
            return text
        return text + ("\n" if text and not text.endswith("\n") else "") + line + "\n"
    return "".join(row for row in lines if row.strip() != line)


def skill_links():
    source = os.environ.get("CLAUDE_SKILLS_DIR") or os.path.join(claude_dir(), "skills")
    return {os.path.join(os.path.expanduser("~"), ".agents", "skills", name): os.path.join(source, name)
            for name in SKILLS if os.path.isdir(os.path.join(source, name))}


def link_skills(enable):
    """~/.agents/skills, which Codex, dsh and Antigravity read."""
    for link, target in skill_links().items():
        ours = os.path.islink(link) and os.readlink(link) == target
        if enable and not os.path.lexists(link):
            os.makedirs(os.path.dirname(link), exist_ok=True)
            os.symlink(target, link)
        elif not enable and ours:
            os.unlink(link)


def write(path, text):
    path = os.path.realpath(path)
    if text is None:
        if os.path.exists(path):
            os.unlink(path)
        return
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, temporary = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".drsg-")
    with os.fdopen(fd, "w", encoding="utf-8", errors="surrogateescape") as stream:
        stream.write(text)
    os.chmod(temporary, os.stat(path).st_mode & 0o777 if os.path.exists(path) else 0o600)
    os.replace(temporary, path)


def edits(enable, status=None):
    """({path: (old text, new text)}, names left alone). `status`: see status_edit."""
    home, out = codex_home(), {}
    old = read(os.path.join(home, "config.toml"))
    new, yours = toml_edit(old or "", enable, top_keys(), tables())
    new, more = status_edit(new, status if enable else False)
    yours += more
    out[os.path.join(home, "config.toml")] = (old, new or None)
    for name, edit in (("hooks.json", hooks_edit), ("AGENTS.md", agents_edit),
                       ("rules/drsg.rules", lambda text, on: RULES if on else None)):
        old = read(os.path.join(home, name))
        out[os.path.join(home, name)] = (old, edit(old, enable))
    old = read(bashrc())
    new = bashrc_edit(old, enable)
    out[bashrc()] = (old, new if new or old == "" else None)
    for name in codex_rules.FILES:
        path = os.path.join(home, "drsg", name)
        out[path] = (read(path), shared_rule(name) if enable else None)
    return out, yours


def apply(enable, project_plans, status=None):
    changes, yours = edits(enable, status)
    for path, (old, new) in changes.items():
        if old != new:
            write(path, new)
            print("   %s %s%s" % ("updated" if new else "removed", path,
                                  " (takes effect in a new shell)" if path == bashrc() else ""))
    if not enable and os.path.isdir(os.path.join(codex_home(), "drsg")):
        try:
            os.rmdir(os.path.join(codex_home(), "drsg"))
        except OSError:
            pass  # something of the user's is in it
    link_skills(enable or bool(codex_project.elsewhere("codex")))
    for name in yours if enable else ():
        print("   kept your own %s in config.toml; the kit's was not written" % name)
    for project, planned in project_plans:
        for line in codex_agents.apply(project, planned):
            print("   " + line)


# ---- check ------------------------------------------------------------------
def positions():
    """{event: where the kit's hook is}, as Codex writes it in its trust records."""
    data = json.loads(read(os.path.join(codex_home(), "hooks.json")) or "{}").get("hooks", {})
    found = {event: our_group(data.get(event, [])) for event in hook_groups()}
    return {event: "%s:%s:0" % (re.sub(r"(?<!^)(?=[A-Z])", "_", event).lower(), at)
            for event, at in found.items() if at is not None}


def ours(key):
    """The position in a key of Codex, None when it is not about the user's hooks.json."""
    path, _, position = key.partition(":")
    return position if os.path.realpath(path) == os.path.realpath(os.path.join(codex_home(), "hooks.json")) else None


def untrusted():
    """Events whose hook has no trust record. Codex compares a hash as well: see not_running()."""
    states = (parse(read(os.path.join(codex_home(), "config.toml")) or "").get("hooks") or {}).get("state") or {}
    known = {ours(key) for key, state in states.items()
             if state.get("trusted_hash") and state.get("enabled") is not False}
    return [event for event, position in positions().items() if position not in known]


def ask_codex():
    """{position: whether Codex runs that hook}, None when it does not say. Calls no model."""
    server = timer = None

    def stop():
        try:
            os.killpg(server.pid, signal.SIGKILL)   # `codex` is a script that starts the program
        except OSError:
            pass
    try:
        server = subprocess.Popen(["codex", "app-server"], text=True, start_new_session=True,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        timer = threading.Timer(CODEX_WAIT, stop)
        timer.start()

        def ask(method, **params):
            server.stdin.write(json.dumps({"jsonrpc": "2.0", "id": method, "method": method, "params": params}) + "\n")
            server.stdin.flush()
            for line in server.stdout:
                reply = json.loads(line)
                if reply.get("id") == method:
                    return reply["result"]
            raise ValueError("no answer to " + method)

        ask("initialize", clientInfo={"name": "drsg-harness-kit", "version": "1"})
        server.stdin.write('{"jsonrpc": "2.0", "method": "initialized"}\n')
        return {ours(hook["key"]): hook["enabled"] and hook["trustStatus"] in ("trusted", "managed")
                for entry in ask("hooks/list", cwds=[codex_home()])["data"] for hook in entry["hooks"]}
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return None
    finally:
        if timer:
            timer.cancel()
        if server:
            stop()
            server.communicate()


def not_running():
    """(events whose hook Codex skips, whether that is certain). Codex skips a hook without
    a trust record and one that changed since; only Codex itself can tell the second."""
    missing, where = untrusted(), positions()
    if len(missing) == len(where):
        return missing, True
    runs = ask_codex()
    if runs is None:
        return missing, False
    return [event for event in where if event in missing or not runs.get(where[event])], True


def check():
    """[(ok, line)] for the audit; empty when no project uses Codex."""
    projects = codex_project.projects()
    if not projects:
        return []
    out, again = [], "run setup.sh --project %s --codex" % shlex.quote(projects[0])
    try:
        changes, yours = edits(True)
        waiting, certain = not_running()
        rules = [codex_agents.check(path, TOOLS) for path in projects if os.path.isdir(path)]
    except (ValueError, ImportError, AttributeError) as exc:
        return [(False, "Codex configuration cannot be read (%s)" % type(exc).__name__)]
    for path, (old, new) in changes.items():
        if old != new:
            out.append((False, "%s: kit settings missing or outdated; %s" % (path, again)))
    if waiting:
        out.append((False, "Codex hooks not trusted: %s; start codex and trust them "
                           "(codex exec skips untrusted hooks silently)" % ", ".join(waiting)))
    if not certain:
        out.append((True, "note: Codex did not say whether it still trusts the hooks; one that changed since you "
                          "trusted it is not reported. Start codex: it lists those"))
    out += [(True, "note: config.toml has your own %s; the kit's is not used" % name) for name in yours]
    out += [(False, line) for line in rules if line]
    if "CLAUDE.md" in (parse(read(os.path.join(codex_home(), "config.toml")) or "")
                       .get("project_doc_fallback_filenames") or ()):
        out.append((True, "note: project_doc_fallback_filenames in config.toml makes Codex read CLAUDE.md "
                          "where there is no AGENTS.md"))
    if os.path.exists(os.path.join(codex_home(), "AGENTS.override.md")):
        out.append((True, "note: AGENTS.override.md hides the kit's rules in AGENTS.md"))
    return out or [(True, "Codex configuration in place for %d project(s)" % len(projects))]


def plans(projects, enable=True):
    return codex_agents.plans(projects, TOOLS, "codex", enable)


def main(argv):
    if argv == ["check"]:
        lines = check()
        for ok, line in lines:
            print("%s %s" % ("ok  " if ok else "FAIL", line))
        return 0 if all(ok for ok, _ in lines) else 1
    projects = codex_project.projects()
    if argv == ["refresh"]:
        if projects:
            apply(True, plans(projects))
            waiting = not_running()[0]
            if waiting:
                print("   Codex hooks not trusted yet: %s; start codex and trust them" % ", ".join(waiting))
        return 0
    if argv in (["statusline", "on"], ["statusline", "off"]):
        if projects:
            apply(True, plans(projects), argv[1] == "on")
        return 0
    if len(argv) == 2 and argv[0] == "uses":
        return 0 if os.path.realpath(argv[1]) in projects else 1
    if len(argv) != 2 or argv[0] not in ("on", "off"):
        print(__doc__, file=sys.stderr)
        return 2
    project = os.path.realpath(argv[1])
    if argv[0] == "on":
        if not os.path.isfile(os.path.join(project, ".drsg", "env")):
            print("ERROR: %s has no memory layer yet; run setup.sh --project first" % project, file=sys.stderr)
            return 1
        projects = projects + ([] if project in projects else [project])
    else:
        projects = [path for path in projects if path != project]
    apply(bool(projects), plans(projects) + ([] if argv[0] == "on" else plans([project], False)))
    write(codex_project.registry_path(), json.dumps({"projects": projects}, indent=2) + "\n" if projects else None)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (ValueError, ImportError, AttributeError) as error:
        print("ERROR: nothing was written: %s: %s" % (type(error).__name__, error), file=sys.stderr)
        sys.exit(1)
