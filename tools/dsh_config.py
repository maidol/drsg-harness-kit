#!/usr/bin/env python3
"""Write, remove and check the kit's part of the user's dsh (deepseek-harness) configuration.

  dsh_config.py on DIR     use the kit from dsh in DIR (setup.sh --project DIR --dsh)
  dsh_config.py off DIR    stop; the last project also removes everything here
  dsh_config.py uses DIR   exit 0 when DIR uses it, 1 when not
  dsh_config.py refresh    rewrite for the listed projects; nothing when none is
  dsh_config.py check      print what is missing; exit 1 when something is

Everything is one marked block at the top of $DSH_HOME/cordis.patch.yml, the
list dsh applies however it is started. At the top, the user's own entries come
later and win, and taking the block out gives the file back byte for byte.
"""
import json
import os
import re
import shlex
import shutil
import subprocess
import sys

import codex_agents
import codex_config
import codex_project

TOOLS = os.path.dirname(os.path.abspath(__file__))
BEGIN = "# drsg-harness-kit:begin (written by setup.sh --dsh; changes in here are overwritten)\n"
END = "# drsg-harness-kit:end\n"
PACKAGE, TESTED = "@deepseek-ai/dsh", "0.3.0-rc.5"


def patch_path():
    home = os.environ.get("DSH_HOME") or os.path.join(os.path.expanduser("~"), ".dsh")
    return os.path.join(home, "cordis.patch.yml")


def entries(theirs):
    """(our entries, names of the MCP servers left out because the user has their own)."""
    servers = {
        # dsh-plugin.mjs adds the token when dsh connects.
        "drsg": ("memory", {"transport": "streamable-http",
                            "url": codex_config.tables()["mcp_servers.drsg"]["url"]}),
        "codegraph": ("codegraph", {"transport": "stdio", "command": "python3",
                                    "args": [os.path.join(TOOLS, "codegraph-router.py")]}),
    }
    yours = [name for name in servers
             if re.search(r"^[^#\n]*\bserverName[\"']?:\s*[\"']?%s[\"']?\s*(?:[,}#]|$)" % name, theirs, re.M)]
    return [{"id": "drsg-kit", "name": os.path.join(TOOLS, "dsh-plugin.mjs")}] + [
        {"id": "drsg-kit-" + short, "name": "@deepseek-ai/dsh-mcp-client", "config": dict({"serverName": name}, **config)}
        for name, (short, config) in servers.items() if name not in yours], yours


def edit(text, enable):
    """(the file with or without our block, servers left to the user). JSON is YAML."""
    text = text or ""
    if (text.count(BEGIN), text.count(END)) not in ((0, 0), (1, 1)) or text.find(END) < text.find(BEGIN):
        raise ValueError("a kit marker in it is missing, repeated or out of order")
    head, _, rest = text.partition(BEGIN)
    theirs = head + (rest.partition(END)[2] if rest else "")
    if not enable:
        return theirs or None, []
    if any(not re.match(r"[\s#]|-(?!--)", line) for line in theirs.splitlines() if line) or re.match(r"(\s*(#.*)?\n)*\s+-", theirs):
        raise ValueError("it is not a plain list with its items at the start of a line")
    ours, yours = entries(theirs)
    lines = ["    - %s: %s\n" % (key, json.dumps(value)) if key == "id" else "      %s: %s\n" % (key, json.dumps(value))
             for entry in ours for key, value in entry.items()]
    return BEGIN + "- insert:\n" + "".join(lines) + END + theirs, yours


def version(command):
    """The version a command prints, as text, or None."""
    try:
        out = subprocess.run([command, "--version"], capture_output=True, text=True, timeout=20,
                             stdin=subprocess.DEVNULL).stdout
    except (OSError, subprocess.TimeoutExpired):
        return None
    return out.strip().lstrip("v") or None


def unmet():
    """Why dsh cannot run here, or None."""
    if not shutil.which("dsh"):
        return "dsh is not installed; install it with: npm install -g %s@%s" % (PACKAGE, TESTED)
    node = version("node")
    found = re.match(r"(\d+)\.(\d+)\.(\d+)", node or "")
    parts = tuple(int(part) for part in found.groups()) if found else (0,)
    if parts[0] == 24 and parts >= (24, 22, 3) or parts >= (26, 13, 1):
        return None
    return "dsh needs Node 24.22.3 or later in 24, or 26.13.1 or later; `node` is %s" % (node or "not there")


def untested():
    found = version("dsh")
    return None if found == TESTED else "note: the kit was tested with dsh %s, this is %s" % (TESTED, found or "unknown")


def apply(enable):
    path = patch_path()
    old = codex_agents.load(path)
    try:
        new, yours = edit(old, enable)
    except ValueError as exc:
        raise SystemExit("ERROR: %s not changed: %s" % (path, exc))
    if new != old:
        codex_config.write(path, new)
        print("   %s %s" % ("updated" if new else "removed", path))
    codex_config.link_skills(enable or bool(codex_project.projects()))
    for name in yours:
        print("   kept your own MCP server %s; the kit's was not written" % name)


def check():
    """[(ok, line)] for the audit; empty when no project uses dsh."""
    projects = codex_project.projects("dsh")
    if not projects:
        return []
    out, path = [], patch_path()
    again = "run setup.sh --project %s --dsh" % shlex.quote(projects[0])
    old = codex_agents.load(path)
    try:
        new, yours = edit(old, True)
        if new != old:
            out.append((False, "%s: kit settings missing or outdated; %s" % (path, again)))
        out += [(True, "note: %s has your own MCP server %s; the kit's is not used" % (path, name)) for name in yours]
    except ValueError as exc:
        out.append((False, "%s cannot be used: %s" % (path, exc)))
    reason = unmet()
    note = None if reason else untested()
    if reason or note:
        out.append((not reason, reason or note))
    return out or [(True, "dsh configuration in place for %d project(s)" % len(projects))]


def main(argv):
    if argv == ["check"]:
        lines = check()
        for ok, line in lines:
            print("%s %s" % ("ok  " if ok else "FAIL", line))
        return 0 if all(ok for ok, _ in lines) else 1
    projects = codex_project.projects("dsh")
    if argv == ["refresh"]:
        if projects:
            apply(True)
        return 0
    if len(argv) == 2 and argv[0] == "uses":
        return 0 if os.path.realpath(argv[1]) in projects else 1
    if len(argv) != 2 or argv[0] not in ("on", "off"):
        print(__doc__, file=sys.stderr)
        return 2
    project = os.path.realpath(argv[1])
    if argv[0] == "on":
        reason = unmet() if os.path.isfile(os.path.join(project, ".drsg", "env")) else \
            "%s has no memory layer yet; run setup.sh --project first" % project
        if reason:
            print("ERROR: nothing was set up for dsh: %s" % reason, file=sys.stderr)
            return 1
        projects = projects + ([] if project in projects else [project])
    else:
        projects = [path for path in projects if path != project]
    apply(bool(projects))
    if argv[0] == "on" and untested():
        print("   " + untested())
    codex_config.write(codex_project.registry_path("dsh"),
                       json.dumps({"projects": projects}, indent=2) + "\n" if projects else None)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
