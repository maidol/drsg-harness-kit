#!/usr/bin/env bash
# Each mutation of the one-shot check must be killed by its paired case in poller-headless.sh.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
KILLED=0; BAD=0

mutate() {   # $1 = name, $2 = paired case, $3 = whole line to find, $4 = replacement ("" deletes)
  local dir="$T/$1"
  cp -r "$HERE/../tools" "$dir"
  if ! python3 - "$dir/event-poller.py" "$3" "$4" <<'PY'
import sys
path, old, new = sys.argv[1:]
lines = open(path, encoding="utf-8").read().split("\n")
if lines.count(old) != 1:
    raise SystemExit("anchor not unique: %r (%d)" % (old, lines.count(old)))
i = lines.index(old)
lines[i:i + 1] = [new] if new else []
open(path, "w", encoding="utf-8").write("\n".join(lines))
PY
  then echo "NOT RUN $1"; BAD=$((BAD+1)); return; fi
  if ! ONLY="$2" bash "$HERE/poller-headless.sh" >"$T/control" 2>&1; then
    echo "NOT RUN $1 (case $2 fails unmutated)"; BAD=$((BAD+1)); return
  fi
  if ONLY="$2" POLLER="$dir/event-poller.py" bash "$HERE/poller-headless.sh" >"$T/out" 2>&1; then
    echo "SURVIVED $1 ($2)"; BAD=$((BAD+1))
  else
    echo "killed $1 ($2): $(grep -m1 '^FAIL' "$T/out")"; KILLED=$((KILLED+1))
  fi
}

CHECK='    if one_shot(session_pid):'
FLAGS='    return bool(pid) and any(a in ("-p", "--print") for a in cmdline(pid)[1:])'
mutate no-check print_start "$CHECK" '    if False:'
mutate session-start-only print_stop "$CHECK" '    if hook.get("hook_event_name") == "SessionStart" and one_shot(session_pid):'
mutate entrypoint-prefix sdk_no_flag "$CHECK" '    if os.environ.get("CLAUDE_CODE_ENTRYPOINT", "").startswith("sdk-"):'
mutate substring-match flag_in_prompt "$FLAGS" '    return bool(pid) and any("-p" in a or "--print" in a for a in cmdline(pid)[1:])'
mutate no-versions-rule versions_print '                     or re.search(r"/claude/versions/\d+(\.\d+)+$", argv[0])' ''

echo "MUTATIONS killed $KILLED/5, bad $BAD"
[ "$KILLED" -eq 5 ] && [ "$BAD" -eq 0 ]
