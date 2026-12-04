#!/usr/bin/env bash
# Event lanes of background sessions (`claude --bg`): the identity process's
# environment is the background service's, so the lane comes from the caller's
# own DRSG_BG_LANES. Fake Claude Code processes stand in for the service's and
# the session's. ONLY=T3 runs one section; the last line is "PASS n/n".
set -u
unset DRSG_EVENT_LANES DRSG_BG_LANES EVENT_POLL_OWNER_PID CLAUDE_CODE_SESSION_ID CLAUDE_CONFIG_DIR
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS="${TOOLS:-$HERE/../tools}"
POLLER="$TOOLS/event-poller.py"
T="$(mktemp -d)"
PIDS=()
trap 'kill "${PIDS[@]}" 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/proj/.drsg" "$T/mem" "$T/home"; touch "$T/proj/.drsg/env"
EVENTS='[{"key":"e_a","kind":"handoff","summary":"a","from_project":"a","status":"open"},
 {"key":"e_b","kind":"handoff","summary":"b","from_project":"b","status":"open"},
 {"key":"e_other","kind":"handoff","summary":"o","from_project":"other","status":"open"}]'
echo "$EVENTS" > "$T/events.json"
export HOME="$T/home" DRSG_MEM_DIR="$T/mem" EVENT_POLL_TICK=1 EVENT_POLL_FAKE="$T/events.json" CLAUDE_PROJECT_DIR="$T/proj"
STATE="$T/mem/poller/$(python3 -c 'import hashlib,os,sys; print(hashlib.sha1(os.path.realpath(sys.argv[1]).encode()).hexdigest()[:12])' "$T/proj")"
RAN=0; OK=0
check() { RAN=$((RAN+1)); if [ "$2" = "$3" ]; then OK=$((OK+1)); echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; fi; }
want() { [ -z "${ONLY:-}" ] || [ "$ONLY" = "$1" ]; }
reset() { rm -rf "$T/mem/poller"; echo "$EVENTS" > "$T/events.json"; }
# A background session's identity process. $@ = what the background service's environment carries.
bg() {
  OWNER=$( (env "$@" bash -c 'exec -a "claude bg-pty-host" bash -c "while :; do sleep 1; done" x --bg-pty-host' >/dev/null 2>&1 & echo $!) )
  PIDS+=($OWNER)
  until tr '\0' ' ' <"/proc/$OWNER/cmdline" | grep -q -- --bg-pty-host; do sleep 0.05; done
}
# A foreground session's identity process.
fg() { OWNER=$( (env "$@" sleep 300 >/dev/null 2>&1 & echo $!) ); PIDS+=($OWNER); }
# In every helper below $1 = identity pid and the rest = the session's own environment.
run() { local p=$1; shift; echo "{\"session_id\":\"s$p\",\"hook_event_name\":\"Stop\"}" | env "$@" EVENT_POLL_OWNER_PID=$p timeout "${LIMIT:-5}" python3 "$POLLER" 2>/dev/null; echo $?; }
woke() { grep "wake s$1:" "$STATE/poller.log" 2>/dev/null | tail -1 | sed "s/.*wake s$1: //"; }
lease_pid() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pid"])' "$STATE/$1" 2>/dev/null || echo none; }
leases() { (cd "$STATE" && ls lease*.json 2>/dev/null | tr '\n' ' '); }
# $1 = identity pid, $2 = queried pid; prints "event.py lanes | hook lanes"
lanes() {
  local me=$1 asked=$2; shift 2
  env "$@" EVENT_POLL_OWNER_PID=$me python3 - "$TOOLS" "$asked" <<'PY'
import importlib.util, os, sys
tools, pid = sys.argv[1], int(sys.argv[2])
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module
event = load("event", os.path.join(tools, "event.py"))
hook = load("common", os.path.join(tools, "templates/hooks/drsg_hook_common.py"))
print(",".join(event.process_lanes(pid)), "|", ",".join(hook._hook_lanes(pid)))
PY
}
# The whole SessionStart lane line. ASKED=pid makes the lane lookup ask about another process.
line() {
  local p=$1; shift
  env "$@" EVENT_POLL_OWNER_PID=$p python3 - "$TOOLS" "$T/proj" "s$p" "${ASKED:-}" <<'PY'
import importlib.util, os, sys
tools, proj, sid, asked = sys.argv[1:5]
spec = importlib.util.spec_from_file_location("common", os.path.join(tools, "templates/hooks/drsg_hook_common.py"))
common = importlib.util.module_from_spec(spec)
spec.loader.exec_module(common)
if asked:
    real, calls = common._claude_pid, []
    def fake():
        calls.append(1)
        return int(asked) if len(calls) == 2 else real()
    common._claude_pid = fake
print(common._owner_context(proj, sid, "startup"))
PY
}
# the MCP event_take tool with the lane omitted
take() {
  local p=$1; shift
  env "$@" EVENT_POLL_OWNER_PID=$p python3 - "$TOOLS" "$T/proj" <<'PY' 2>/dev/null
import importlib.util, os, sys
tools, proj = sys.argv[1:3]
sys.argv = [os.path.join(tools, "mcp_events.py"), proj]
spec = importlib.util.spec_from_file_location("mcp_events", sys.argv[0])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
os.environ["DRSG_TOKEN"] = "t"
try:
    m.call_tool("event_take", {}, "t")
    print("taken")
except ValueError as e:
    print("refused: %s" % e)
PY
}
OWN='本会话是车道 %s 的 Event owner：只执行待办轮询唤醒你处理的 Event；列表里其他 Event 只读，不要执行，也不要 event_done。默认车道现在没有 Event owner：没有车道的发件项目发来的 Event 不会唤醒任何会话；要有人处理，开一个不声明车道的会话。'
DEF='本会话是这个项目的 Event owner：按 Event 流程处理。'
whole() { printf '当前声明车道 %s；pid %s；来源 startup；%s 以本条为准，更早的车道声明作废。' "$1" "$2" "$3"; }

# T1. a declared lane is taken whatever the service carries
if want T1; then
reset; bg DRSG_EVENT_LANES=b; A=$OWNER
check "T1 declared session wakes"              "$(run $A DRSG_EVENT_LANES=b DRSG_BG_LANES=a)" 2
check "T1 it is woken for its lane only"       "$(woke $A)" e_a
check "T1 only its lane's lease exists"        "$(leases)" "lease.a.json "
check "T1 SessionStart line"                   "$(line $A DRSG_EVENT_LANES=b DRSG_BG_LANES=a)" \
  "$(whole 'a（后台会话：本会话声明）' $A "$(printf "$OWN" a)")"
fi

# T2. two sessions on one service keep their own lanes
if want T2; then
reset; bg DRSG_EVENT_LANES=b; A=$OWNER; bg DRSG_EVENT_LANES=b; B=$OWNER
run $A DRSG_BG_LANES=a >/dev/null; run $B DRSG_BG_LANES=b >/dev/null
check "T2 first session holds lane a"          "$(lease_pid lease.a.json)" "$A"
check "T2 second session holds lane b"         "$(lease_pid lease.b.json)" "$B"
check "T2 each is woken for its own"           "$(woke $A) $(woke $B)" "e_a e_b"
fi

# T3. nothing declared: the default lane, not the service's
if want T3; then
for own in unset empty; do
  reset; bg DRSG_EVENT_LANES=a; A=$OWNER
  extra=(DRSG_EVENT_LANES=a); [ $own = empty ] && extra+=(DRSG_BG_LANES=)
  check "T3 $own: both readers say default"    "$(lanes $A $A "${extra[@]}")" "* | *"
  run $A "${extra[@]}" >/dev/null
  check "T3 $own: only the default lease"      "$(leases)" "lease.json "
done
fi

# T5. the line says where the lane came from, and says so when it cannot tell
if want T5; then
reset; bg DRSG_EVENT_LANES=b; A=$OWNER; run $A DRSG_EVENT_LANES=b >/dev/null
check "T5 undeclared line"                     "$(line $A DRSG_EVENT_LANES=b)" \
  "$(whole '默认车道（后台会话：默认，未声明 DRSG_BG_LANES）' $A "$DEF")"
check "T5 old variable set in settings"        "$(line $A DRSG_EVENT_LANES=a)" \
  "$(whole '默认车道（后台会话：默认，未声明 DRSG_BG_LANES；后台会话不认 DRSG_EVENT_LANES，请改用 DRSG_BG_LANES）' $A "$DEF")"
check "T5 no usable name"                      "$(line $A DRSG_EVENT_LANES=b DRSG_BG_LANES=x/y)" \
  "$(whole '默认车道（后台会话：认不出，DRSG_BG_LANES 里没有可用的车道名，按默认车道）' $A "$DEF")"
reset; bg DRSG_BG_LANES=a; I=$OWNER; run $I DRSG_BG_LANES=a >/dev/null
check "T5 same value as the service: default"  "$(lanes $I $I DRSG_BG_LANES=a)" "* | *"
check "T5 same value as the service: line"     "$(line $I DRSG_BG_LANES=a)" \
  "$(whole '默认车道（后台会话：认不出，DRSG_BG_LANES 与后台服务带的值相同，按默认车道）' $I "$DEF")"
check "T5 another value than the service's"    "$(lanes $I $I DRSG_BG_LANES=b)" "b | b"
fi

# T6. poller, hooks and the MCP tools answer with the same lane
if want T6; then
reset; bg DRSG_EVENT_LANES=b; A=$OWNER; bg DRSG_EVENT_LANES=b; C=$OWNER
run $A DRSG_BG_LANES=a >/dev/null
LIMIT=2 run $C DRSG_BG_LANES=a >/dev/null
check "T6 both readers agree"                  "$(lanes $C $C DRSG_EVENT_LANES=b DRSG_BG_LANES=a)" "a | a"
check "T6 event_take takes the declared lane"  "$(take $C DRSG_EVENT_LANES=b DRSG_BG_LANES=a)" taken
check "T6 that lease now names it"             "$(lease_pid lease.a.json)" "$C"
fi

# T7. the lane is read from the caller's environment only for the caller itself
if want T7; then
reset; bg DRSG_EVENT_LANES=b; A=$OWNER; bg DRSG_EVENT_LANES=b; B=$OWNER
run $A >/dev/null
check "T7 asking about another session"        "$(lanes $A $B DRSG_BG_LANES=a)" "* | *"
check "T7 its line"                            "$(ASKED=$B line $A)" \
  "$(whole '默认车道（后台会话：认不出：查询的不是本会话进程）' $A "$DEF")"
fi

# T8. the real ancestor walk, on the process shapes of a background session
if want T8; then
cat >"$T/walk.py" <<'PY'
import importlib.util, os, sys
tools = sys.argv[1]
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module
event = load("event", os.path.join(tools, "event.py"))
hook = load("common", os.path.join(tools, "templates/hooks/drsg_hook_common.py"))
print(",".join(event.process_lanes(event._claude_process()[0])), "|",
      ",".join(hook._hook_lanes(hook._claude_pid())))
PY
walk() {   # $1 = argv[0] of the process under the host, $2 = its argument. As with
  # --settings, DRSG_BG_LANES appears below the session process, not in its /proc.
  env DRSG_EVENT_LANES=svc WALK="$T/walk.py" TOOLS="$TOOLS" INNER="$1" ARG="$2" \
    bash -c 'exec -a "claude bg-pty-host" bash -c "$1" x --bg-pty-host' _ \
    'bash -c '\''exec -a "$INNER" bash -c "DRSG_BG_LANES=a python3 \"\$WALK\" \"\$TOOLS\"; exit \$?" x "$ARG"'\''; exit $?'
}
check "T8 bg-spare shape"                      "$(walk 'claude bg-spare' --bg-spare)" "a | a"
check "T8 versions shape"                      "$(walk /opt/claude/versions/9.9.9 --session-id)" "a | a"
check "T8 foreground claude nested in one"     "$(walk claude nested)" "svc | svc"
fi

# T9. foreground sessions are untouched
if want T9; then
reset; fg DRSG_EVENT_LANES=a; A=$OWNER
check "T9 DRSG_EVENT_LANES still declares"     "$(lanes $A $A DRSG_BG_LANES=b)" "a | a"
run $A >/dev/null
check "T9 foreground line is unchanged"        "$(line $A DRSG_BG_LANES=b)" "$(whole a $A "$(printf "$OWN" a)")"
fi

# T10. a lane taken by hand without declaring it stays through the next poll
if want T10; then
reset; fg; A=$OWNER
run $A >/dev/null
env EVENT_POLL_OWNER_PID=$A python3 "$POLLER" --take --lane b </dev/null >/dev/null 2>&1
check "T10 the manual takeover holds"          "$(lease_pid lease.b.json)" "$A"
LIMIT=3 run $A >/dev/null
check "T10 and still holds after a new poll"   "$(lease_pid lease.b.json)" "$A"
fi

# T11. the launcher offers no lane menu for a background session, and says why
if want T11; then
mkdir -p "$T/bin" "$T/lanes-proj/.drsg"; printf 'a\nb\n' >"$T/lanes-proj/.drsg/lanes"
printf '#!/usr/bin/env bash\necho "ARGS:$* lanes=${DRSG_EVENT_LANES-unset}"\n' >"$T/bin/claude"; chmod +x "$T/bin/claude"
HINT='Background sessions ignore DRSG_EVENT_LANES and have no lane menu; declare a lane with: claude --bg "<task>" --settings '\''{"env":{"DRSG_BG_LANES":"<lane>"}}'\'''
launch() {   # $@ = environment assignments, then --, then the arguments of claude
  local -a vars=()
  while [ "$1" != -- ]; do vars+=("$1"); shift; done; shift
  (cd "$T/lanes-proj" && env -u CLAUDECODE PATH="$T/bin:$PATH" CLAUDE_PICK_MODEL=0 "${vars[@]}" \
    PICKER="$TOOLS/claude-model-picker.sh" bash -c '. "$PICKER"; claude "$@"' _ "$@" </dev/null 2>"$T/launch.err")
}
check "T11 --bg: launched as asked"            "$(launch CLAUDE_PICK_FORCE_TTY=1 -- --bg hi)" "ARGS:--bg hi lanes=unset"
check "T11 --bg: only the hint"                "$(cat "$T/launch.err")" "$HINT"
check "T11 --background without a terminal"    "$(launch -- --background hi; cat "$T/launch.err")" "ARGS:--background hi lanes=unset
$HINT"
check "T11 inherited variable: no second note" "$(launch CLAUDE_PICK_FORCE_TTY=1 CLAUDECODE=1 DRSG_EVENT_LANES=a -- --bg hi; cat "$T/launch.err")" "ARGS:--bg hi lanes=a
$HINT"
check "T11 lane already declared: silent"      "$(launch CLAUDE_PICK_FORCE_TTY=1 -- --bg hi --settings '{"env":{"DRSG_BG_LANES":"a"}}' >/dev/null; cat "$T/launch.err")" ""
fi

echo "PASS $OK/$RAN"
[ "$OK" -eq "$RAN" ] && { [ -n "${ONLY:-}" ] || [ "$RAN" -eq 34 ]; }
