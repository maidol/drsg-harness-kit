#!/usr/bin/env bash
# A one-shot session (`claude -p` / `--print`) must not poll or take a lease (tools/event-poller.py).
# ONLY=<case> runs one case. The last line is "PASS n/n" only when every check ran and passed.
set -u
# the poller reads lanes from the session process's environment, which the stand-ins inherit from here
unset DRSG_EVENT_LANES
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POLLER="${POLLER:-$HERE/../tools/event-poller.py}"
T="$(mktemp -d)"
PIDS=()
trap 'kill "${PIDS[@]}" 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/proj/.drsg" "$T/mem" "$T/home"; touch "$T/proj/.drsg/env"
echo '[{"key":"e1","kind":"handoff","summary":"x","status":"open"}]' > "$T/events.json"
export DRSG_MEM_DIR="$T/mem" EVENT_POLL_TICK=1 EVENT_POLL_FAKE="$T/events.json" CLAUDE_PROJECT_DIR="$T/proj"
STATE="$T/mem/poller/$(python3 -c 'import hashlib,os,sys; print(hashlib.sha1(os.path.realpath(sys.argv[1]).encode()).hexdigest()[:12])' "$T/proj")"
RAN=0; OK=0
check() { RAN=$((RAN+1)); if [ "$2" = "$3" ]; then OK=$((OK+1)); echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; fi; }

# a stand-in session process: its argv ends with the arguments given
session() {
  OWNER=$( (python3 -c 'import time; time.sleep(300)' "$@" >/dev/null 2>&1 & echo $!) ); PIDS+=("$OWNER")
  for _ in $(seq 50); do grep -qa 'time.sleep' "/proc/$OWNER/cmdline" && break; sleep 0.1; done
}
# $1 = sid, $2 = session pid, $3 = hook event, $4 = CLAUDE_CODE_ENTRYPOINT, $5 = seconds, $6 = lane or empty
hook() {
  local lane=(-u DRSG_EVENT_LANES)
  [ -n "${6:-}" ] && lane=("DRSG_EVENT_LANES=$6")
  printf '{"session_id":"%s","hook_event_name":"%s"}\n' "$1" "$3" \
    | env "${lane[@]}" HOME="$T/home" CLAUDE_CODE_ENTRYPOINT="$4" EVENT_POLL_OWNER_PID="$2" \
        timeout "$5" python3 "$POLLER" >/dev/null 2>&1
  echo $?
}
holder() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("session_id",""))' "$STATE/${1:-lease.json}" 2>/dev/null; }
files() { ls "$STATE" 2>/dev/null | grep -v -e '^poller\.log' -e '^lock$' | tr '\n' ' '; }
leases() { cat "$STATE"/lease*.json 2>/dev/null | sha256sum; }
diag_lines() { sed -n 's/^[^ ]* [0-9]* //p' "$STATE/poller.log" 2>/dev/null | grep -Fxc "$1"; }
reset() { rm -rf "$T/mem/poller"; }

case_print_start() {
  reset; session -p; local A=$OWNER
  check "-p SessionStart returns 0 within 1s"     "$(hook headless-start "$A" SessionStart sdk-cli 1)" 0
  check "-p SessionStart writes no state file"    "$(files)" ""
  check "-p SessionStart logs the skip line"      "$(diag_lines "diag branch=skip_non_interactive sid=headless pid=$A")" 1
}
# another session holds the lease; $1 = hook event
other_holds() {
  reset; session --model haiku; HOLDER_PID=$OWNER
  hook other "$HOLDER_PID" Stop cli 5 >/dev/null
  BEFORE_LEASE="$(leases)"; BEFORE_FILES="$(files)"
}
skips_beside_holder() {   # $1 = hook event, $2 = the flag
  other_holds; session "$2" "Reply with the word ok."; local A=$OWNER
  check "$2 $1 returns 0 within 1s"       "$(hook oneshot "$A" "$1" sdk-cli 1)" 0
  check "$2 $1 leaves the lease bytes"    "$(leases)" "$BEFORE_LEASE"
  check "$2 $1 adds no state file"        "$(files)" "$BEFORE_FILES"
}
case_print_stop()        { skips_beside_holder Stop -p; }
case_print_stopfailure() { skips_beside_holder StopFailure -p; }
case_long_print()        { skips_beside_holder Stop --print; }
case_print_lane() {
  reset; export DRSG_EVENT_LANES=side; session -p; unset DRSG_EVENT_LANES; local A=$OWNER
  check "-p with an inherited lane returns 0"  "$(hook lane-oneshot "$A" Stop cli 1 side)" 0
  check "-p with an inherited lane takes none" "$(files)" ""
}
takes_lease() {   # $1 = label, $2 = entrypoint, rest = session argv
  local label="$1" entry="$2"; shift 2
  reset; session "$@"; local A=$OWNER
  check "$label wakes"           "$(hook keeps "$A" Stop "$entry" 5)" 2
  check "$label holds the lease" "$(holder)" keeps
}
case_interactive()    { takes_lease "interactive session" cli --model haiku; }
case_sdk_no_flag()    { takes_lease "sdk-cli entrypoint without -p" sdk-cli --session-id 0000 --model haiku; }
case_flag_in_prompt() { takes_lease "-p inside the prompt" cli --permission-mode plan "Reply ok, not -p or --print"; }
case_print_session_end() {
  other_holds; session -p; local A=$OWNER
  check "-p SessionEnd returns 0"                 "$(hook other "$A" SessionEnd sdk-cli 5)" 0
  check "-p SessionEnd keeps another's lease"     "$(leases)" "$BEFORE_LEASE"
}

# The shape of a background session started without a spare: `claude bg-pty-host` above a
# process whose argv[0] is .../claude/versions/<n>. EVENT_POLL_OWNER_PID stays unset here:
# it would replace the very ancestor walk under test.
versions_hook() {   # $1 = sid, $2 = the versions process's own argument, $3 = seconds
  printf '{"session_id":"%s","hook_event_name":"Stop"}\n' "$1" > "$T/hook.json"
  env -u EVENT_POLL_OWNER_PID -u DRSG_EVENT_LANES HOME="$T/home" CLAUDE_CODE_ENTRYPOINT=sdk-cli \
    FLAG="$2" SECS="$3" POLLER="$POLLER" HOOK="$T/hook.json" PIDFILE="$T/versions.pid" \
    bash -c 'exec -a claude bash -c "$1" outer --bg-pty-host' _ \
    '( exec -a /opt/claude/versions/9.9.9 bash -c '\''echo $$ > "$PIDFILE"; timeout "$SECS" python3 "$POLLER" < "$HOOK" >/dev/null 2>&1; echo $?'\'' inner "$FLAG" ); true'
}
case_versions_print() {
  reset
  check "versions process with -p returns 0"      "$(versions_hook ver-oneshot -p 1)" 0
  check "versions process with -p writes no state" "$(files)" ""
  check "versions process is the one logged"      "$(diag_lines "diag branch=skip_non_interactive sid=ver-ones pid=$(cat "$T/versions.pid")")" 1
}
case_versions_no_flag() {
  reset
  check "versions process without -p wakes"           "$(versions_hook ver-bg --session-id 5)" 2
  check "versions process without -p holds the lease" "$(holder)" ver-bg
}

CASES="print_start print_stop print_stopfailure long_print print_lane interactive sdk_no_flag flag_in_prompt print_session_end versions_print versions_no_flag"
for c in ${ONLY:-$CASES}; do "case_$c"; done
echo "PASS $OK/$RAN"
[ "$RAN" -gt 0 ] && [ "$OK" -eq "$RAN" ] && { [ -n "${ONLY:-}" ] || [ "$RAN" -eq 27 ]; }
