#!/usr/bin/env bash
# A Codex process between this kit and an outer Claude Code session: the owner
# lookups stop there instead of claiming the outer session. Fake processes
# stand in for both. ONLY=T1 runs one section; the last line is "PASS n/n".
set -u
unset EVENT_POLL_OWNER_PID DRSG_EVENT_LANES DRSG_BG_LANES CLAUDE_CONFIG_DIR CLAUDE_SESSION_ID
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export TOOLS="${TOOLS:-$HERE/../tools}"
T="$(mktemp -d)"; export T
HOLDER=""
trap '[ -n "$HOLDER" ] && kill "$HOLDER" 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/proj/.drsg" "$T/mem" "$T/home"; touch "$T/proj/.drsg/env"
echo '[{"key":"e1","kind":"handoff","summary":"x","from_project":"a","status":"open"}]' >"$T/events.json"
export HOME="$T/home" DRSG_MEM_DIR="$T/mem" CLAUDE_PROJECT_DIR="$T/proj" \
  EVENT_POLL_FAKE="$T/events.json" EVENT_POLL_TICK=1
STATE="$T/mem/poller/$(python3 -c 'import hashlib,os,sys; print(hashlib.sha1(os.path.realpath(sys.argv[1]).encode()).hexdigest()[:12])' "$T/proj")"
RAN=0; OK=0
check() { RAN=$((RAN+1)); if [ "$2" = "$3" ]; then OK=$((OK+1)); echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; fi; }
want() { [ -z "${ONLY:-}" ] || [ "$ONLY" = "$1" ]; }

cat >"$T/probe.py" <<'PY'
import importlib.util, os, sys
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, os.path.join(os.environ["TOOLS"], path))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module
sys.path.insert(0, os.environ["TOOLS"])
event = load("event", "event.py")
if sys.argv[1] == "refusal":
    print("refused" if event.owner_refusal(os.environ["T"] + "/proj").startswith("refused: ") else "allowed")
    sys.exit(0)
poller = load("poller", "event-poller.py")
hook = load("common", "templates/hooks/drsg_hook_common.py")
def name(pid):
    try:
        return "claude" if pid == int(open(os.environ["T"] + "/claude.pid").read()) else str(pid)
    except OSError:
        return str(pid)
print(name(poller.owner_process()[0]), name(hook._claude_pid()), name(event._claude_process()[0]))
PY
# The layers below are files, so argv[1] is a path the lookups also read.
echo 'python3 "$T/probe.py" "$@"; exit $?' >"$T/run.sh"
cp "$T/run.sh" "$T/fix-claude-hooks.sh"
cp "$T/run.sh" "$T/codex"
echo 'echo $$ >"$T/claude.pid"; "$@"; exit $?' >"$T/outer.sh"
echo 'timeout 3 python3 "$TOOLS/event-poller.py" <"$T/stop.json" >/dev/null 2>&1; echo $?' >"$T/poll.sh"
echo '{"session_id":"s1","hook_event_name":"Stop"}' >"$T/stop.json"
claude() { bash -c 'exec -a claude bash "$T/outer.sh" "$@"' _ "$@"; }
codex() { bash -c 'exec -a /opt/codex/bin/codex bash "$@"' _ "$@"; }
export -f codex claude

if want T1; then
  check "T1 Codex inside Claude: no owner" "$(claude codex "$T/run.sh" who)" "None None 0"
fi
if want T2; then
  rm -f "$T/claude.pid"
  check "T2 a Codex prompt that says claude" "$(codex "$T/fix-claude-hooks.sh" who)" "None None 0"
fi
if want T3; then
  echo 'claude bash "$T/run.sh" who; exit $?' >"$T/inner.sh"
  check "T3 Claude inside Codex: that Claude" "$(codex "$T/inner.sh")" "claude claude claude"
fi
if want T4; then
  check "T4 a script named codex is not Codex" "$(claude bash "$T/codex" who)" "claude claude claude"
fi
if want T5; then
  rm -rf "$T/mem/poller"
  check "T5 poller exit status in Codex" "$(claude codex "$T/poll.sh")" "0"
  check "T5 poller takes no lease in Codex" "$(cd "$STATE" && ls | grep -c '^lease.*json$')" "0"
fi
if want T6; then
  rm -rf "$T/mem/poller"; mkdir -p "$STATE"
  check "T6 no owner: Codex may close" "$(claude codex "$T/run.sh" refusal)" "allowed"
  sleep 300 & HOLDER=$!
  python3 - "$HOLDER" "$STATE/lease.json" <<'PY'
import json, sys, time
pid = int(sys.argv[1])
start = int(open("/proc/%d/stat" % pid).read().rsplit(")", 1)[1].split()[19])
json.dump({"session_id": "owner", "pid": pid, "start": start, "updated": int(time.time())}, open(sys.argv[2], "w"))
PY
  check "T6 live owner: Codex is refused" "$(claude codex "$T/run.sh" refusal)" "refused"
  check "T6 live owner: a person's shell is allowed" "$(EVENT_POLL_OWNER_PID=0 bash "$T/run.sh" refusal)" "allowed"
fi
echo "PASS $OK/$RAN"
[ "$OK" -eq "$RAN" ]
