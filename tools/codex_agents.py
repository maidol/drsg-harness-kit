"""A project's AGENTS.md: the kit's project rules for Codex, dsh and Antigravity, one set for all.

The same blocks CLAUDE.md gets, reworded, between the same markers.
They are made from the kit's templates; CLAUDE.md is never a source. The only
thing looked up in it is whether it pulls AGENTS.md in, because Claude Code
would then read both sets. Such a project's AGENTS.md is left without them, and
the session gets them instead: codex-hook.py, dsh-hook.py and agy-hook.py run this file.
"""
import importlib.util
import json
import os
import re
import subprocess
import sys

import codex_project
import codex_rules
import superpowers_docs

MARKERS = {
    "events": ("<!-- drsg-memory:events:begin -->", "<!-- drsg-memory:events:end -->"),
    "compact": ("<!-- BEGIN DRSG COMPACT INSTRUCTIONS -->", "<!-- END DRSG COMPACT INSTRUCTIONS -->"),
    "archive": ("<!-- drsg-memory:superpowers-docs:begin -->", "<!-- drsg-memory:superpowers-docs:end -->"),
    "graph": ("<!-- drsg-codegraph:begin -->", "<!-- drsg-codegraph:end -->"),
}
EXCLUDE = "# drsg-harness-kit\n%s\n"


def in_graph(project, tools):
    spec = importlib.util.spec_from_file_location("codegraph_router", os.path.join(tools, "codegraph-router.py"))
    router = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(router)
    return any(os.path.realpath(entry["path"]) == os.path.realpath(project) for entry in router.load_registry())


def blocks(project, tools):
    """{name: text} of the blocks this project gets, under the same switches as CLAUDE.md."""
    def template(name):
        with open(os.path.join(tools, "templates", name), encoding="utf-8") as stream:
            return stream.read().rstrip("\r\n")
    out = {}
    if not os.path.exists(superpowers_docs.compact_opt_out_path(project)):
        out["events"] = template("cross-project-events.md")
        out["compact"] = "\n".join((MARKERS["compact"][0], template("compact-instructions.md"), MARKERS["compact"][1]))
    archive = superpowers_docs.inspect_project(project)
    if archive["active"]:
        out["archive"] = codex_rules.reword(superpowers_docs.render_block(archive["reviewer"], archive["slug"]),
                                            codex_rules.ARCHIVE, "superpowers-docs.md").strip()
    if in_graph(project, tools):
        out["graph"] = codex_rules.graph(template("codegraph-rules.md"), project, os.path.join(tools, "codegraph.sh"))
    return out


def imported(project):
    """Whether CLAUDE.md pulls AGENTS.md in."""
    return bool(re.search(r"(?<![\w`/.])@(?:\./)?AGENTS\.md\b", load(os.path.join(project, "CLAUDE.md")) or ""))


def edit(text, wanted):
    """`text` with exactly the `wanted` blocks; None when a marker is missing or repeated."""
    for name, (begin, end) in MARKERS.items():
        if (text.count(begin), text.count(end)) not in ((0, 0), (1, 1)) or text.find(end) < text.find(begin):
            return None
        block = wanted.get(name)
        start, stop = text.find(begin), text.find(end) + len(end)
        if start >= 0 and block:
            text = text[:start] + block + text[stop:]
        elif start >= 0:
            # With the blank line that was put before it.
            start -= text[:start].endswith("\n\n") or text[:start] == "\n"
            text = text[:start] + text[stop + text[stop:].startswith("\n"):]
        elif block:
            text += ("" if not text else "\n" if text.endswith("\n") else "\n\n") + block + "\n"
    return text


def git(project, *args):
    env = {name: value for name, value in os.environ.items() if not name.startswith("GIT_")}
    done = subprocess.run(["git", "-C", project] + list(args), capture_output=True, text=True, env=env)
    return done.returncode, done.stdout.rstrip("\n")


def load(path):
    try:
        with open(path, encoding="utf-8", errors="surrogateescape", newline="") as stream:
            return stream.read()
    except FileNotFoundError:
        return None


def save(path, text):
    path = os.path.realpath(path)
    superpowers_docs._atomic_write(path, text.encode("utf-8", "surrogateescape"), superpowers_docs._mode(path, 0o644))


def plan(project, tools, enable):
    """(old text, new text, why it must stay as it is or None). Writes nothing."""
    path, other = os.path.join(project, "AGENTS.md"), os.path.join(project, "CLAUDE.md")
    old, again = load(path), "; then run setup.sh --project %s" % project
    if os.path.islink(path) and not os.path.realpath(path).startswith(os.path.realpath(project) + os.sep):
        return old, old, "it links to a file outside the project" if enable else None
    if os.path.exists(path) and os.path.exists(other) and os.path.samefile(path, other):
        return old, old, "it is the same file as CLAUDE.md; make it a file of its own" + again if enable else None
    new = edit(old or "", blocks(project, tools) if enable and not imported(project) else {})
    if new is None:
        return old, old, "a kit marker in it is missing, repeated or out of order; repair it" + again
    return old, old if new == (old or "") else new if new.strip() else None, None


def exclude(project, add):
    """Keep a new AGENTS.md out of git status the way CLAUDE.md is; True when it is ignored."""
    code, prefix = git(project, "rev-parse", "--show-prefix")
    if code:
        return False
    path = os.path.join(project, git(project, "rev-parse", "--git-path", "info/exclude")[1])
    entry, text = EXCLUDE % ("/" + prefix + "AGENTS.md"), load(path) or ""
    if not add:
        if entry in text:
            save(path, text.replace(entry, "", 1))
        return False
    if git(project, "check-ignore", "-q", "AGENTS.md")[0] == 0:
        return True
    if git(project, "check-ignore", "-q", "CLAUDE.md")[0]:
        return False
    os.makedirs(os.path.dirname(path), exist_ok=True)
    save(path, text + ("" if not text or text.endswith("\n") else "\n") + entry)
    return True


def apply(project, planned):
    """Carry out plan(); the lines to print."""
    path, (old, new, blocked) = os.path.join(project, "AGENTS.md"), planned
    if blocked:
        return ["WARNING: %s not changed: %s" % (path, blocked)]
    if old == new:
        return []
    if new is None:
        os.unlink(path)
        exclude(project, False)
        return ["removed " + path]
    if old is None:
        ignored = exclude(project, True)
        save(path, new)
        return ["created %s%s" % (path, " (ignored by git, like CLAUDE.md)" if ignored else "; git does not ignore it")]
    save(path, new)
    tracked = git(project, "ls-files", "--error-unmatch", "--", "AGENTS.md")[0] == 0
    return ["updated %s%s" % (path, "; the change shows in git diff" if tracked else "")]


def plans(projects, tools, agent, enable=True):
    """What to do to each AGENTS.md, worked out before any file is written. The blocks
    stay where another agent than `agent` still uses them."""
    kept = codex_project.elsewhere(agent)
    return [(path, plan(path, tools, enable or path in kept)) for path in projects if os.path.isdir(path)]


def check(project, tools):
    """What the audit reports for one project, or None."""
    old, new, blocked = plan(project, tools, True)
    path = os.path.join(project, "AGENTS.md")
    if blocked:
        return "%s has no current kit rules: %s" % (path, blocked)
    return "%s: kit rules missing or outdated; run setup.sh --project %s" % (path, project) if old != new else None


def main():
    """The rules, where AGENTS.md must not hold them, for the hooks of each agent."""
    project = os.environ["CLAUDE_PROJECT_DIR"]
    # A resumed session still has the ones it started with.
    if json.load(sys.stdin).get("source") == "resume" or not imported(project):
        return
    rules = "\n\n".join(blocks(project, os.path.dirname(os.path.abspath(__file__))).values())
    if rules:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext":
                          "Rules of this project, in addition to its AGENTS.md:\n\n" + rules}}, ensure_ascii=False))


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        # Like every hook of the kit: a failure never blocks the session.
        print("[drsg-codex-rules] %s" % type(exc).__name__, file=sys.stderr)
