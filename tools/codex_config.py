#!/usr/bin/env python3
"""Write, remove and check the kit's part of the user's Codex configuration.

  codex_config.py on DIR     use the kit from Codex in DIR (setup.sh --codex)
  codex_config.py off DIR    stop; the last project also removes everything here
  codex_config.py refresh    rewrite for the listed projects; nothing when none is

Codex, its trust screen and claude-code-router edit config.toml too, and write
between our lines. So only our own keys are touched, one by one; the result is
parsed and every other value must be unchanged, or no file is written.
"""
import copy
import json
import os
import re
import shlex
import sys
import tempfile

import codex_project

TOOLS = os.path.dirname(os.path.abspath(__file__))
MARK = "# drsg-harness-kit"
HEADER = re.compile(r"\s*\[")


def codex_home():
    return os.environ.get("CODEX_HOME") or os.path.join(os.path.expanduser("~"), ".codex")


def read(path):
    try:
        with open(path, encoding="utf-8") as stream:
            return stream.read()
    except FileNotFoundError:
        return None


def tool(name, *args):
    return " ".join(["python3", shlex.quote(os.path.join(TOOLS, name))] + list(args))


def top_keys():
    return {"project_doc_fallback_filenames": ["CLAUDE.md"], "project_doc_max_bytes": 131072}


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


def hook_groups():
    def group(event, timeout, matcher=None, **extra):
        entry = dict({"type": "command", "command": tool("codex-hook.py", event), "timeout": timeout}, **extra)
        return dict({"matcher": matcher} if matcher else {}, hooks=[entry])
    return {"SessionStart": group("SessionStart", 15, "startup|resume|clear|compact", additionalContextLimit=0),
            "UserPromptSubmit": group("UserPromptSubmit", 10),
            "PreToolUse": group("PreToolUse", 10, "^(Bash|apply_patch)$")}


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


def toml_edit(text, enable):
    """(new text, names left alone because the user defined them)."""
    before, lines, yours = parse(text), text.splitlines(), []
    owned = {}
    for key, value in reversed(list(top_keys().items())):
        at = key_line(lines, key, 0, MARK)
        if at is None and key in before:
            yours.append(key)
            continue
        owned.setdefault("", {})[key] = value
        if at is not None:
            del lines[at]
        if enable:
            lines.insert(at or 0, "%s = %s  %s" % (key, json.dumps(value), MARK))
    for table, values in tables().items():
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
        if not enable and (at + 1 == len(lines) or not lines[at + 1].strip() or HEADER.match(lines[at + 1])):
            del lines[at - 1:at + 1]
            if at > 1 and not lines[at - 2].strip():
                del lines[at - 2]
    after_text = "\n".join(lines) + "\n" if lines else ""
    after = parse(after_text)
    kept = all((lookup(after, table) or {}).get(key) == value for table, values in owned.items()
               for key, value in values.items())
    if foreign(before, owned) != foreign(after, owned) or enable and not kept:
        raise ValueError("config.toml has a layout this script cannot edit safely")
    return (text if after == before else after_text), yours


# ---- hooks.json -------------------------------------------------------------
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


def write(path, text):
    path = os.path.realpath(path)
    if text is None:
        if os.path.exists(path):
            os.unlink(path)
        return
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, temporary = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".drsg-")
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        stream.write(text)
    os.chmod(temporary, os.stat(path).st_mode & 0o777 if os.path.exists(path) else 0o600)
    os.replace(temporary, path)


def edits(enable):
    """({path: (old text, new text)}, names left alone)."""
    home, out = codex_home(), {}
    old = read(os.path.join(home, "config.toml"))
    new, yours = toml_edit(old or "", enable)
    out[os.path.join(home, "config.toml")] = (old, new or None)
    old = read(os.path.join(home, "hooks.json"))
    out[os.path.join(home, "hooks.json")] = (old, hooks_edit(old, enable))
    return out, yours


def apply(enable):
    changes, yours = edits(enable)
    for path, (old, new) in changes.items():
        if old != new:
            write(path, new)
            print("   %s %s" % ("updated" if new else "removed", path))
    for name in yours if enable else ():
        print("   kept your own %s in config.toml; the kit's was not written" % name)


def main(argv):
    projects = codex_project.projects()
    if argv == ["refresh"]:
        if projects:
            apply(True)
        return 0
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
    apply(bool(projects))
    write(codex_project.registry_path(), json.dumps({"projects": projects}, indent=2) + "\n" if projects else None)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (ValueError, ImportError, AttributeError) as error:
        print("ERROR: nothing was written: %s: %s" % (type(error).__name__, error), file=sys.stderr)
        sys.exit(1)
