#!/usr/bin/env bash
# Show the declared Event lane in the Claude Code status line (opt-in).
set -euo pipefail

if [ "$#" -ne 1 ] || { [ "$1" != enable ] && [ "$1" != disable ] && [ "$1" != upgrade ]; }; then
  printf 'Usage: lane-statusline-config.sh {enable|disable|upgrade}\n' >&2
  exit 2
fi

exec python3 - "$1" "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" <<'PY'
import json
import os
import shlex
import stat
import sys
import tempfile

action, shown = sys.argv[1], sys.argv[2]
path = os.path.realpath(shown)

# lane-label.py works out the lane by the hooks' rules; the shell fallback covers
# a kit that was removed or a Python that cannot start.
LABEL = 'python3 -I "${DRSG_MEM_DIR:-$HOME/.drsg-memory}/tools/lane-label.py"'
STANDALONE = LABEL + ' 2>/dev/null || printf "lane:?"'
PREFIX = "CLAUDE_HUD_ALLOW_EXTRA_CMD=1 "
SUFFIX = " --extra-cmd '" + LABEL + ' --json 2>/dev/null || printf "{\\"label\\":\\"lane:?\\"}"' + "'"
# What earlier versions wrote: enable and upgrade replace these, disable removes them.
LANE = '"$(printf %s "${DRSG_EVENT_LANES:-default}" | tr -cd "A-Za-z0-9._,-")"'
LEGACY_STANDALONE = 'printf "lane:%s" ' + LANE
LEGACY_SUFFIX = " --extra-cmd '" + 'printf "{\\"label\\":\\"lane:%s\\"}" ' + LANE + "'"
# The unfiltered form that was written by hand before this script existed.
OLD_SUFFIX = " --extra-cmd '" + 'printf "{\\"label\\":\\"lane:%s\\"}" "${DRSG_EVENT_LANES:-default}"' + "'"


def fail(reason):
    sys.exit("ERROR: lane status line not changed: %s (%s)" % (reason, shown))


def is_plain_hud(command):
    """One claude-hud invocation that can safely take more arguments."""
    if "\n" in command or "--extra-cmd" in command or "CLAUDE_HUD_ALLOW_EXTRA_CMD" in command:
        return False
    lexer = shlex.shlex(command, posix=True, punctuation_chars=True)
    lexer.whitespace_split = True
    lexer.commenters = ""
    try:
        words = list(lexer)
    except ValueError:
        return False
    if any(word.startswith("#") or (word and not set(word) - set("();<>|&")) for word in words):
        return False
    # The script must be an argument by itself, not text inside `bash -c '...'`.
    return any(word.startswith(("/", "~", "$")) and word.endswith("claude-hud/statusline.mjs")
               for word in words)


def kit_base(command):
    """The user's own HUD command inside one that the kit wrote, else None."""
    for suffix in (SUFFIX, LEGACY_SUFFIX, OLD_SUFFIX):
        if command.startswith(PREFIX) and command.endswith(suffix):
            base = command[len(PREFIX):-len(suffix)]
            if is_plain_hud(base):
                return base
    return None


try:
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    data = json.loads(text) if text.strip() else {}
except FileNotFoundError:
    data = {}
except (OSError, ValueError):
    if action == "upgrade":
        sys.exit(0)
    fail("settings.json cannot be read as JSON")
if action == "upgrade" and not isinstance(data, dict):
    sys.exit(0)
if not isinstance(data, dict):
    fail("settings.json is not a JSON object")

current = data.get("statusLine")
command = current.get("command") if isinstance(current, dict) else None
ours = isinstance(command, str) and current.get("type") == "command"
base = kit_base(command) if ours else None
legacy = ours and (command == LEGACY_STANDALONE or (base is not None and not command.endswith(SUFFIX)))

if action == "upgrade":
    if not legacy:
        sys.exit(0)
    current["command"] = STANDALONE if command == LEGACY_STANDALONE else PREFIX + base + SUFFIX
elif action == "disable":
    if ours and command in (STANDALONE, LEGACY_STANDALONE):
        del data["statusLine"]
    elif base is not None:
        current["command"] = base
    else:
        print("lane status line: nothing of the kit's to remove in " + shown)
        sys.exit(0)
elif current is None:
    data["statusLine"] = {"type": "command", "command": STANDALONE}
elif not ours:
    fail("statusLine is not a command")
elif command == STANDALONE or (base is not None and command.endswith(SUFFIX)):
    print("lane status line: already enabled in " + shown)
    sys.exit(0)
elif command == LEGACY_STANDALONE:
    current["command"] = STANDALONE
elif base is not None:
    current["command"] = PREFIX + base + SUFFIX
elif is_plain_hud(command):
    current["command"] = PREFIX + command + SUFFIX
else:
    fail("the existing statusLine is not a plain claude-hud command without --extra-cmd")

directory = os.path.dirname(path)
os.makedirs(directory, exist_ok=True)
mode = stat.S_IMODE(os.stat(path).st_mode) if os.path.exists(path) else 0o600
fd, tmp = tempfile.mkstemp(prefix=".lane-statusline.", dir=directory)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(data, handle, indent=2, ensure_ascii=False)
        handle.write("\n")
    os.chmod(tmp, mode)
    os.replace(tmp, path)
finally:
    if os.path.exists(tmp):
        os.unlink(tmp)
print("lane status line: %sd in %s" % (action, shown))
PY
