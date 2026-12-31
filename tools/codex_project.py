#!/usr/bin/env python3
"""Projects that use the kit from another agent: `setup.sh --project DIR --codex`, `--dsh`, `--antigravity`.

Codex runs user-level hooks and MCP servers in every directory, and starts them
in the session's directory, not the project root. Everything here asks this
list first, so a cloned repository that brings its own .drsg/env is ignored.
"""
import json
import os

AGENTS = ("codex", "dsh", "antigravity")


def memory_dir():
    return os.environ.get("DRSG_MEM_DIR") or os.path.join(os.path.expanduser("~"), ".drsg-memory")


def registry_path(agent="codex"):
    return os.path.join(memory_dir(), agent + ".json")


def projects(agent="codex"):
    """Registered project roots; an unreadable list counts as empty."""
    try:
        with open(registry_path(agent), encoding="utf-8") as stream:
            found = json.load(stream)["projects"]
        return [path for path in found if isinstance(path, str) and os.path.isabs(path)]
    except (OSError, ValueError, KeyError, TypeError):
        return []


def find(directory, agent="codex"):
    """The innermost registered project that holds `directory`, or None."""
    here = os.path.realpath(directory)
    held = [path for path in projects(agent)
            if os.path.commonpath((here, os.path.realpath(path))) == os.path.realpath(path)]
    return max(held, key=lambda path: len(os.path.realpath(path)), default=None)


def elsewhere(agent):
    """Projects that use the kit from an agent other than `agent`: these share its skills and AGENTS.md blocks."""
    return {path for name in AGENTS if name != agent for path in projects(name)}


def session_env(root, agent="codex"):
    """Environment for a kit script run from Codex or dsh. Lanes and the project are an
    outer Claude Code session's when it was started from one: drop them."""
    env = {name: value for name, value in os.environ.items()
           if name not in ("CLAUDE_PROJECT_DIR", "DRSG_EVENT_LANES", "DRSG_BG_LANES", "DRSG_AGENT_SESSION")}
    env["DRSG_HARNESS"] = agent
    if root:
        env["CLAUDE_PROJECT_DIR"] = root
    return env
