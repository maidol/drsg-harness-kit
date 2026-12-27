#!/usr/bin/env python3
"""Projects that use the kit from Codex: `setup.sh --project DIR --codex` lists them.

Codex runs user-level hooks and MCP servers in every directory, and starts them
in the session's directory, not the project root. Everything here asks this
list first, so a cloned repository that brings its own .drsg/env is ignored.
"""
import json
import os


def memory_dir():
    return os.environ.get("DRSG_MEM_DIR") or os.path.join(os.path.expanduser("~"), ".drsg-memory")


def registry_path():
    return os.path.join(memory_dir(), "codex.json")


def projects():
    """Registered project roots; an unreadable list counts as empty."""
    try:
        with open(registry_path(), encoding="utf-8") as stream:
            found = json.load(stream)["projects"]
        return [path for path in found if isinstance(path, str) and os.path.isabs(path)]
    except (OSError, ValueError, KeyError, TypeError):
        return []


def find(directory):
    """The innermost registered project that holds `directory`, or None."""
    here = os.path.realpath(directory)
    held = [path for path in projects()
            if os.path.commonpath((here, os.path.realpath(path))) == os.path.realpath(path)]
    return max(held, key=lambda path: len(os.path.realpath(path)), default=None)


def session_env(root):
    """Environment for a kit script run from Codex. Lanes and the project are an
    outer Claude Code session's when Codex was started from one: drop them."""
    env = {name: value for name, value in os.environ.items()
           if name not in ("CLAUDE_PROJECT_DIR", "DRSG_EVENT_LANES", "DRSG_BG_LANES")}
    env["DRSG_HARNESS"] = "codex"
    if root:
        env["CLAUDE_PROJECT_DIR"] = root
    return env
