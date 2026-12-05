#!/usr/bin/env bash
# Checks for tools/lane-statusline-config.sh and setup.sh --lane-statusline.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOGGLE="$HERE/../tools/lane-statusline-config.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
unset EVENT_POLL_OWNER_PID DRSG_BG_LANES CLAUDE_CONFIG_DIR
mkdir -p "$T/mem"; ln -s "$HERE/../tools" "$T/mem/tools"
export DRSG_MEM_DIR="$T/mem"
RAN=0; OK=0
check() { RAN=$((RAN+1)); if [ "$2" = "$3" ]; then OK=$((OK+1)); echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; fi; }

HUD="'/usr/bin/node' '/h/.claude/plugins/claude-hud/statusline.mjs'"
settings() { echo "$T/$1/settings.json"; }
seed() { mkdir -p "$T/$1"; printf '%s\n' "$2" > "$(settings "$1")"; }
seed_command() { mkdir -p "$T/$1"; jq -n --arg c "$2" '{keep: 1, statusLine: {type: "command", command: $c, padding: 0}}' > "$(settings "$1")"; }
toggle() { CLAUDE_CONFIG_DIR="$T/$1" bash "$TOGGLE" "$2" >/dev/null 2>&1; echo $?; }
command_of() { jq -r '.statusLine.command // "none"' "$(settings "$1")"; }

# Run a status line command as a session would: the shell running it stands in for
# the session's process, so the lane comes from the environment given here.
as_session() { sh -c 'export EVENT_POLL_OWNER_PID=$$; eval "$1"' sh "$1"; }
# The HUD gets the lane through --extra-cmd; run that argument as the HUD would.
hud_label() { as_session "$(python3 -c 'import shlex,sys; w=shlex.split(sys.argv[1]); print(w[w.index("--extra-cmd")+1])' "$(command_of "$1")")"; }

seed_command hud "$HUD"
chmod 640 "$(settings hud)"
check "enable wraps a claude-hud command" "$(toggle hud enable)" 0
check "wrapped command allows the extra command" "$(command_of hud | grep -c "^CLAUDE_HUD_ALLOW_EXTRA_CMD=1 .*statusline.mjs' --extra-cmd ")" 1
check "label defaults to the default lane" "$(unset DRSG_EVENT_LANES; hud_label hud)" '{"label":"lane:default"}'
check "label shows declared lanes" "$(DRSG_EVENT_LANES=a.1,b_2 hud_label hud)" '{"label":"lane:a.1,b_2"}'
check "an unusable name is the default lane" "$(DRSG_EVENT_LANES='x"}\y' hud_label hud)" '{"label":"lane:default"}'
check "mode is preserved" "$(stat -c %a "$(settings hud)")" 640
check "other settings are preserved" "$(jq -c '[.keep, .statusLine.padding]' "$(settings hud)")" '[1,0]'
before="$(cat "$(settings hud)")"
check "second enable succeeds" "$(toggle hud enable)" 0
check "second enable changes nothing" "$(cat "$(settings hud)")" "$before"
check "disable succeeds" "$(toggle hud disable)" 0
check "disable restores the user's command" "$(command_of hud)" "$HUD"

OLD="CLAUDE_HUD_ALLOW_EXTRA_CMD=1 $HUD --extra-cmd 'printf \"{\\\"label\\\":\\\"lane:%s\\\"}\" \"\${DRSG_EVENT_LANES:-default}\"'"
seed_command old "$OLD"
check "enable upgrades the hand-written form" "$(toggle old enable)/$(command_of old | grep -c 'lane-label.py')" 0/1
check "upgraded command has one prefix" "$(command_of old | grep -o CLAUDE_HUD_ALLOW_EXTRA_CMD | wc -l | tr -d ' ')" 1

mkdir -p "$T/none"
check "enable creates settings when there are none" "$(toggle none enable)" 0
check "standalone command prints the lane" "$(DRSG_EVENT_LANES=rev as_session "$(command_of none)")" lane:rev
check "new settings file is private" "$(stat -c %a "$(settings none)")" 600
check "disable removes the standalone status line" "$(toggle none disable)/$(jq 'has("statusLine")' "$(settings none)")" 0/false

n=0
for other in "my-statusline.sh" "$HUD --extra-cmd 'date'" "$HUD | cat" "$HUD; date" "$HUD # note" \
    "bash -c 'exec node /h/claude-hud/statusline.mjs'" "CLAUDE_HUD_ALLOW_EXTRA_CMD=1 $HUD"; do
  n=$((n+1)); seed_command "other$n" "$other"
  before="$(cat "$(settings "other$n")")"
  check "enable refuses: $other" "$(toggle "other$n" enable)" 1
  check "refused file is unchanged: $other" "$(cat "$(settings "other$n")")" "$before"
  check "disable leaves it alone: $other" "$(toggle "other$n" disable)/$(command_of "other$n")" "0/$other"
done

seed broken '{not json'
check "enable refuses invalid JSON" "$(toggle broken enable)/$(cat "$(settings broken)")" '1/{not json'
check "unknown action is a usage error" "$(toggle broken toggle)" 2

mkdir -p "$T/link"; seed_command real "$HUD"; ln -s "$(settings real)" "$(settings link)"
check "symlinked settings stay a symlink" "$(toggle link enable)/$([ -L "$(settings link)" ] && echo link)/$(command_of real | grep -c extra-cmd)" 0/link/1

run_setup() {
  HOME="$T/$1-home" DRSG_MEM_DIR="$T/$1-mem" CLAUDE_CONFIG_DIR="$T/$1" \
    bash "$HERE/../setup.sh" --no-skills --no-event-poller --no-streak-hint "${@:2}" >/dev/null 2>&1
}
run_setup default
check "setup leaves the status line alone by default" "$(jq 'has("statusLine")' "$(settings default)")" false
run_setup optin --lane-statusline
check "setup --lane-statusline enables it" "$(DRSG_MEM_DIR="$T/optin-mem" DRSG_EVENT_LANES=q as_session "$(command_of optin)")" lane:q

echo "PASS $OK/$RAN"
[ "$OK" -eq "$RAN" ]
