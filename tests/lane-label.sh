#!/usr/bin/env bash
# The status line label (tools/lane-label.py) and the command that calls it, as
# written by lane-statusline-config.sh. Fake Claude Code processes stand in for
# the session. ONLY=T3 runs one section; the last line is "PASS n/n".
set -u
unset DRSG_EVENT_LANES DRSG_BG_LANES EVENT_POLL_OWNER_PID CLAUDE_CODE_SESSION_ID CLAUDE_CONFIG_DIR
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
TOOLS="${TOOLS:-$REPO/tools}"
SETUP="${SETUP:-$REPO/setup.sh}"
TOGGLE="$TOOLS/lane-statusline-config.sh"
T="$(mktemp -d)"
PIDS=()
trap 'kill "${PIDS[@]}" 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/proj/.drsg" "$T/mem" "$T/home"; touch "$T/proj/.drsg/env"
ln -s "$(cd "$TOOLS" && pwd)" "$T/mem/tools"
export HOME="$T/home" DRSG_MEM_DIR="$T/mem"
RAN=0; OK=0
check() { RAN=$((RAN+1)); if [ "$2" = "$3" ]; then OK=$((OK+1)); echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; fi; }
want() { [ -z "${ONLY:-}" ] || [ "$ONLY" = "$1" ]; }

# A background session's identity process. $@ = what the background service's environment carries.
bg() {
  OWNER=$( (env "$@" bash -c 'exec -a "claude bg-pty-host" bash -c "while :; do sleep 1; done" x --bg-pty-host' >/dev/null 2>&1 & echo $!) )
  PIDS+=($OWNER)
  until tr '\0' ' ' <"/proc/$OWNER/cmdline" | grep -q -- --bg-pty-host; do sleep 0.05; done
}
# A foreground session's identity process.
fg() { OWNER=$( (env "$@" sleep 300 >/dev/null 2>&1 & echo $!) ); PIDS+=($OWNER); }

HUD="'/usr/bin/node' '/h/.claude/plugins/claude-hud/statusline.mjs'"
settings() { echo "$T/$1/settings.json"; }
seed_command() { mkdir -p "$T/$1"; jq -n --arg c "$2" '{statusLine: {type: "command", command: $c}}' > "$(settings "$1")"; }
command_of() { jq -r '.statusLine.command // "none"' "$(settings "$1")"; }
toggle() { CLAUDE_CONFIG_DIR="$T/$1" bash "$TOGGLE" "$2" 2>&1; echo "rc=$?"; }
extra_of() { python3 -c 'import shlex,sys; w=shlex.split(sys.argv[1]); print(w[w.index("--extra-cmd")+1] if "--extra-cmd" in w else "no --extra-cmd")' "$(command_of "$1")"; }

# The two commands exactly as `enable` writes them.
toggle new enable >/dev/null; STANDALONE="$(command_of new)"
seed_command newhud "$HUD"; toggle newhud enable >/dev/null; WRAPPED="$(command_of newhud)"; EXTRA="$(extra_of newhud)"

# $1 = identity pid, rest = the session's own environment. Prints "direct | hud".
labels() {
  local p=$1; shift
  printf '%s | %s' "$(env "$@" EVENT_POLL_OWNER_PID=$p sh -c "$STANDALONE" 2>&1)" \
                   "$(env "$@" EVENT_POLL_OWNER_PID=$p sh -c "$EXTRA" 2>&1)"
}
both() { printf '%s | {"label":"%s"}' "$1" "$1"; }

# T1. foreground: the identity process's environment decides, not the command's own
if want T1; then
fg; A=$OWNER
check "T1 undeclared"            "$(labels $A DRSG_EVENT_LANES=own)" "$(both lane:default)"
fg DRSG_EVENT_LANES=a; A=$OWNER
check "T1 one lane"              "$(labels $A DRSG_EVENT_LANES=own DRSG_BG_LANES=b)" "$(both lane:a)"
fg DRSG_EVENT_LANES=b,a,a; A=$OWNER
check "T1 sorted, no duplicates" "$(labels $A)" "$(both lane:a,b)"
fg 'DRSG_EVENT_LANES=x"}\y'; A=$OWNER
check "T1 no usable name"        "$(labels $A)" "$(both lane:default)"
fi

# T2. background: the session's own DRSG_BG_LANES, never the service's variable
if want T2; then
bg DRSG_EVENT_LANES=zz; A=$OWNER
check "T2 declared"              "$(labels $A DRSG_EVENT_LANES=zz DRSG_BG_LANES=a)" "$(both 'lane(bg):a')"
check "T2 two lanes"             "$(labels $A DRSG_EVENT_LANES=zz DRSG_BG_LANES=b,a)" "$(both 'lane(bg):a,b')"
check "T2 undeclared"            "$(labels $A DRSG_EVENT_LANES=zz)" "$(both 'lane(bg):default')"
fi

# T3. the three "cannot tell" reasons
if want T3; then
bg DRSG_BG_LANES=a; A=$OWNER
check "T3 same value as the service" "$(labels $A DRSG_BG_LANES=a)" "$(both 'lane(bg?):default')"
check "T3 no usable name"            "$(labels $A DRSG_BG_LANES=x/y)" "$(both 'lane(bg?):default')"
# lane-label asks about its own identity process, so this reason cannot arise by
# itself: make the rule's own lookup answer differently from the label's.
bg; B=$OWNER
cat >"$T/other-pid.py" <<'PY'
import os, runpy, sys
tools = sys.argv[1]
sys.path.insert(0, os.path.join(tools, "templates", "hooks"))
sys.dont_write_bytecode = True
import drsg_hook_common as hook
real, calls = hook._claude_pid, []
def other():
    calls.append(1)
    return real() if len(calls) == 1 else 1
hook._claude_pid = other
sys.argv = [os.path.join(tools, "lane-label.py")]
runpy.run_path(sys.argv[0], run_name="__main__")
PY
check "T3 not this session's process" "$(env DRSG_BG_LANES=a EVENT_POLL_OWNER_PID=$B python3 "$T/other-pid.py" "$TOOLS" 2>&1)" 'lane(bg?):default'
fi

# T4. one real process tree: the status line and the SessionStart line agree
if want T4; then
cat >"$T/line.py" <<'PY'
import importlib.util, os, re, sys
spec = importlib.util.spec_from_file_location("common", os.path.join(sys.argv[1], "templates/hooks/drsg_hook_common.py"))
common = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
spec.loader.exec_module(common)
text = common._owner_context(sys.argv[2], "s", "startup")
print(re.match(r"当前声明车道 (.*?)；pid (\d+)", text).group(1, 2))
PY
walk() {   # $1 = argv[0] of the process under the host, $2 = its argument
  env DRSG_EVENT_LANES=zz CMD="$STANDALONE" LINE="$T/line.py" TOOLS="$TOOLS" PROJ="$T/proj" INNER="$1" ARG="$2" \
    bash -c 'exec -a "claude bg-pty-host" bash -c "$1" x --bg-pty-host' _ \
    'bash -c '\''exec -a "$INNER" bash -c "export DRSG_BG_LANES=a; echo \$\$; echo \$PPID; sh -c \"\$CMD\"; echo; python3 \"\$LINE\" \"\$TOOLS\" \"\$PROJ\"; exit 0" x "$ARG"'\''; exit $?'
}
for shape in spare versions; do
  if [ $shape = spare ]; then out="$(walk 'claude bg-spare' --bg-spare 2>&1)"; row=1
  else out="$(walk /opt/claude/versions/9.9.9 --session-id 2>&1)"; row=2; fi
  who="$(printf '%s\n' "$out" | sed -n "${row}p")"
  check "T4 $shape: label and SessionStart line" "$(printf '%s\n' "$out" | sed -n '3,4p')" \
    "$(printf "lane(bg):a\n('a（后台会话：本会话声明）', '%s')" "$who")"
done
fi

# T5. failures: a legal label, exit 0, nothing else printed
if want T5; then
for kind in direct hud; do
  if [ $kind = direct ]; then cmd="$STANDALONE"; expect='lane:?'; else cmd="$EXTRA"; expect='{"label":"lane:?"}'; fi
  check "T5 $kind: script missing" "$(DRSG_MEM_DIR="$T/nowhere" sh -c "$cmd" 2>&1; echo " rc=$?")" "$expect rc=0"
done
check "T5 no such identity process" "$(EVENT_POLL_OWNER_PID=999999999 python3 -I "$TOOLS/lane-label.py" 2>&1; echo " rc=$?")" 'lane:? rc=0'
check "T5 the same, as JSON"        "$(EVENT_POLL_OWNER_PID=999999999 python3 -I "$TOOLS/lane-label.py" --json 2>&1; echo " rc=$?")" '{"label":"lane:?"} rc=0'
mkdir -p "$T/broken/templates/hooks"; cp "$TOOLS/lane-label.py" "$T/broken/"
echo 'def (' > "$T/broken/templates/hooks/drsg_hook_common.py"
check "T5 the hook module is broken" "$(python3 -I "$T/broken/lane-label.py" 2>&1; echo " rc=$?")" 'lane:? rc=0'
if [ "$(id -u)" -ne 0 ]; then   # pid 1: its command line is readable, its environment is not
  check "T5 unreadable environment" "$(EVENT_POLL_OWNER_PID=1 python3 -I "$TOOLS/lane-label.py" 2>&1)" 'lane:?'
fi
fi

# The three forms earlier versions of the kit wrote, as literal text.
LANE='"$(printf %s "${DRSG_EVENT_LANES:-default}" | tr -cd "A-Za-z0-9._,-")"'
FORM_standalone='printf "lane:%s" '"$LANE"
FORM_suffix="CLAUDE_HUD_ALLOW_EXTRA_CMD=1 $HUD --extra-cmd 'printf \"{\\\"label\\\":\\\"lane:%s\\\"}\" $LANE'"
FORM_handwritten="CLAUDE_HUD_ALLOW_EXTRA_CMD=1 $HUD --extra-cmd 'printf \"{\\\"label\\\":\\\"lane:%s\\\"}\" \"\${DRSG_EVENT_LANES:-default}\"'"

# T6-T8. each old form: enable and upgrade rewrite it, disable removes it
n=6
for form in standalone suffix handwritten; do
  if want T$n; then
  eval "old=\$FORM_$form"
  if [ $form = standalone ]; then new="$STANDALONE"; off=none; else new="$WRAPPED"; off="$HUD"; fi
  seed_command "en$n" "$old"
  check "T$n $form: enable" "$(toggle en$n enable)/$(command_of en$n)" \
    "$(printf 'lane status line: enabled in %s\nrc=0' "$(settings en$n)")/$new"
  seed_command "up$n" "$old"
  check "T$n $form: upgrade" "$(toggle up$n upgrade)/$(command_of up$n)" \
    "$(printf 'lane status line: upgraded in %s\nrc=0' "$(settings up$n)")/$new"
  seed_command "dis$n" "$old"
  check "T$n $form: disable" "$(toggle dis$n disable >/dev/null; command_of dis$n)" "$off"
  fi
  n=$((n+1))
done

# T9. upgrade leaves everything else alone and says nothing; disable removes the new forms
if want T9; then
i=0
for other in "$STANDALONE" "$WRAPPED" "my-statusline.sh" "$HUD" "$HUD --extra-cmd 'date'"; do
  i=$((i+1)); seed_command "keep$i" "$other"; before="$(cat "$(settings keep$i)")"
  check "T9 upgrade leaves it ($i)" "$(toggle keep$i upgrade)/$(cat "$(settings keep$i)")" "rc=0/$before"
done
mkdir -p "$T/bad"; echo '{not json' > "$(settings bad)"
check "T9 upgrade, unreadable settings" "$(toggle bad upgrade)/$(cat "$(settings bad)")" 'rc=0/{not json'
check "T9 upgrade, no settings file"    "$(toggle absent upgrade)/$([ -e "$(settings absent)" ] && echo made)" 'rc=0/'
seed_command off1 "$STANDALONE"; seed_command off2 "$WRAPPED"
check "T9 disable the new standalone" "$(toggle off1 disable >/dev/null; command_of off1)" none
check "T9 disable the new wrapped"    "$(toggle off2 disable >/dev/null; command_of off2)" "$HUD"
fi

# T10-T11. setup.sh without --lane-statusline: upgrades the kit's own form, and a failure only warns
bundle() {   # $1 = name: a copy of the checkout with the tools under test
  mkdir -p "$T/$1-bundle"
  tar -C "$REPO" --exclude=.git --exclude=.drsg --exclude=dist --exclude=./tools -cf - . | tar -C "$T/$1-bundle" -xf -
  cp -r "$(cd "$TOOLS" && pwd)" "$T/$1-bundle/tools"; cp "$SETUP" "$T/$1-bundle/setup.sh"
}
setup() {
  HOME="$T/$1-home" DRSG_MEM_DIR="$T/$1-mem" CLAUDE_CONFIG_DIR="$T/$1" \
    bash "$T/$1-bundle/setup.sh" --no-skills --no-event-poller --no-streak-hint >"$T/$1.log" 2>&1
  echo $?
}
if want T10; then
bundle s1; seed_command s1 "$FORM_suffix"
check "T10 setup succeeds"          "$(setup s1)" 0
check "T10 the old form is upgraded" "$(command_of s1)" "$WRAPPED"
check "T10 and setup says so"        "$(grep '^lane status line' "$T/s1.log")" "lane status line: upgraded in $(settings s1)"
fi
if want T11; then
bundle s2; printf '#!/bin/sh\nexit 1\n' > "$T/s2-bundle/tools/lane-statusline-config.sh"; seed_command s2 "$FORM_suffix"
check "T11 setup still succeeds"   "$(setup s2)" 0
check "T11 the warning, whole line" "$(grep 'lane status line' "$T/s2.log")" \
  "   WARNING: lane status line not upgraded; run $T/s2-mem/tools/lane-statusline-config.sh enable"
fi

echo "PASS $OK/$RAN"
[ "$OK" -eq "$RAN" ]
