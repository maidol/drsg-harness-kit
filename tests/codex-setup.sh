#!/usr/bin/env bash
# setup.sh --project DIR with --codex / --no-codex and --dsh / --no-dsh, the agent
# table, and the audit's Codex and dsh layers, in a private HOME. install.sh is a stub here (it needs a
# daemon); tests/setup-reuse-token.sh runs the real one with --codex.
# The last line is "PASS n/n".
set -u
unset CLAUDE_CONFIG_DIR CLAUDE_SKILLS_DIR CLAUDE_PROJECT_DIR CODEX_HOME DRSG_MEM_DIR DRSG_MEM_ADDR
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" PYTHONDONTWRITEBYTECODE=1
KIT="$T/kit"; mkdir -p "$KIT" "$T/bin"
# `codex app-server`: every hook is trusted, but for the event named in $HOME/changed.
cat >"$T/bin/codex" <<'STUB'
#!/usr/bin/env python3
import json, os, re, sys
home = os.environ["HOME"]
changed = open(home + "/changed").read().strip() if os.path.exists(home + "/changed") else ""
for line in sys.stdin:
    ask = json.loads(line)
    hooks = [{"key": "%s/.codex/hooks.json:%s:0:0" % (home, re.sub(r"(?<!^)(?=[A-Z])", "_", event).lower()),
              "enabled": True, "trustStatus": "modified" if event == changed else "trusted"}
             for event in json.load(open(home + "/.codex/hooks.json"))["hooks"]]
    if "id" in ask:
        print(json.dumps({"id": ask["id"], "result": {"data": [{"hooks": hooks}]}}), flush=True)
STUB
chmod +x "$T/bin/codex"
cp -R "$REPO/setup.sh" "$REPO/tools" "$REPO/claude" "$REPO/skills" "$KIT/"
printf '#!/bin/sh\necho "memory layer: $1"\nmkdir -p "$1/.drsg" && touch "$1/.drsg/env"\n' >"$KIT/tools/install.sh"
P="$T/proj"; CX="$HOME/.codex"; TOOLS="$HOME/.drsg-memory/tools"
mkdir -p "$HOME" "$P/.drsg"; touch "$P/.drsg/env"
RAN=0; OK=0
check() { RAN=$((RAN+1)); if [ "$2" = "$3" ]; then OK=$((OK+1)); echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; fi; }
setup() { PATH="$T/bin:/usr/bin:/bin" bash "$KIT/setup.sh" --bin /bin/true "$@" >"$T/out" 2>&1; echo $?; }
agents() { grep '^agents set up for ' "$T/out"; }
codex_layer() {   # [tools directory to run the audit from]
  PATH="$T/bin:$PATH" python3 "${1:-$TOOLS}/audit_deployment.py" --project "$P" --repo "$REPO" --json |
    python3 -c 'import json,sys; [print(l["ok"], *l["details"], sep="\n") for l in json.load(sys.stdin)["layers"] if l["name"] == "L2b: Codex"]'
}

refused() {   # name, expected line, arguments...
  local name="$1" want="$2"; shift 2
  check "$name" "$(setup "$@"; cat "$T/out"; ls -A "$HOME")" "$(printf '1\n%s' "$want")"
}
refused "R1 the old spelling" "ERROR: --codex takes no directory; run ./setup.sh --project $P --codex" --codex "$P"
refused "R1 also for off" "ERROR: --no-codex takes no directory; run ./setup.sh --project $P --no-codex" --no-codex "$P"
refused "R2 without a project" "ERROR: --codex needs a project; run ./setup.sh --project DIR --codex" --codex
refused "R3 on and off" "ERROR: --codex and --no-codex cannot be combined" --project "$P" --codex --no-codex
refused "R3 off and on" "ERROR: --codex and --no-codex cannot be combined" --project "$P" --no-codex --codex
refused "R4 with --all-projects" "ERROR: --all-projects cannot be combined with --codex" --all-projects --codex
sed -i "s/^dsh|dsh|/nil|Nil||\n&/" "$KIT/setup.sh"   # an agent without a script
refused "R5 an agent not supported yet" "ERROR: --nil: Nil is not supported yet; nothing was installed" --project "$P" --codex --nil
refused "R6 an unknown one" "unknown argument '--nope'" --project "$P" --nope
check "R7 the options are in --help and both READMEs" \
  "$(for text in "$(bash "$KIT/setup.sh" --help)" "$(cat "$REPO/README.md")" "$(cat "$REPO/README.zh-CN.md")"; do
       for option in --codex --no-codex --dsh --no-dsh; do grep -c -- "$option" <<<"$text" | sed 's/^[1-9].*/yes/'; done; done | sort -u)" yes

check "S1 a plain setup" "$(setup)" 0
check "S1 names no agents without a project" "$(agents)" ""
check "S1 with a project: Claude Code only" "$(setup --project "$P"; agents)" "$(printf '0\nagents set up for %s: Claude Code' "$P")"
check "S1 writes nothing for others there" "$(find "$P" -type f)" "$P/.drsg/env"
check "S1 leaves Codex alone" "$(ls -d "$CX" "$HOME/.agents" "$HOME/.drsg-memory/codex.json" 2>/dev/null)" ""
check "S1 no audit layer without a Codex project" "$(codex_layer)" ""
check "S2 --codex" "$(setup --codex --project "$P"; agents)" "$(printf '0\nagents set up for %s: Claude Code, Codex' "$P")"
check "S2 after the memory layer" "$(grep -E '^(memory layer|== optional)' "$T/out")" \
  "$(printf 'memory layer: %s\n== optional: Codex on -> %s' "$P" "$P")"
check "S2 says what is left to do" \
  "$(grep -c '^   next: start codex in that project and trust the hooks it lists; until then no guard runs$' "$T/out")" 1
check "S2 hooks run the deployed copy" "$(grep -c "python3 $TOOLS/codex-hook.py" "$CX/hooks.json")" 9
check "S2 a new shell gets the function" "$(bash -c '. "$HOME/.bashrc"; type -t codex')" function
check "S2 both rule files reach Codex" "$(grep -cE '^# (Agent 执行效率|主分支工作流)' "$CX/AGENTS.md")" 2
check "S2 the rule files, from the installed sources" "$(cd "$CX/drsg" 2>/dev/null && ls)" \
  "$(printf 'AGENT-EFFICIENCY-OPERATIONS.md\nAGENT-EFFICIENCY-TESTING.md\nCROSS-PROJECT-COMMIT.md\nCROSS-PROJECT-EXECUTION.md')"
check "S2 the sources are the kit's" "$(diff -r "$REPO/claude" "$HOME/.drsg-memory/claude" 2>&1)" ""
check "S2 the project's AGENTS.md" "$(grep -c '^## Cross-project Events$' "$P/AGENTS.md" 2>/dev/null)" 1
check "S2 the audit line" "$(codex_layer)" "$(printf 'False\nCodex hooks not trusted: SessionStart, UserPromptSubmit, PreToolUse, PermissionRequest, PostToolUse, Stop, SessionEnd, PreCompact, PostCompact; start codex and trust them (codex exec skips untrusted hooks silently)')"
for event in session_start user_prompt_submit pre_tool_use permission_request post_tool_use stop session_end pre_compact post_compact; do
  printf '\n[hooks.state."%s/hooks.json:%s:0:0"]\ntrusted_hash = "sha256:x"\n' "$CX" "$event" >>"$CX/config.toml"
done
for from in "$TOOLS" "$REPO/tools"; do
  check "S2 all in place, audited from $(basename "$(dirname "$from")")" "$(codex_layer "$from")" \
    "$(printf 'True\nCodex configuration in place for 1 project(s)')"
done
echo PreToolUse >"$HOME/changed"
check "S2 the audit names a hook that changed" "$(codex_layer)" \
  "$(printf 'False\nCodex hooks not trusted: PreToolUse; start codex and trust them (codex exec skips untrusted hooks silently)')"
check "S2 setup says it after an upgrade" \
  "$(setup; grep -c '^   Codex hooks not trusted yet: PreToolUse; start codex and trust them$' "$T/out")" "$(printf '0\n1')"
rm "$HOME/changed"
rm "$CX/rules/drsg.rules"
check "S3 the audit names the missing file" "$(codex_layer)" \
  "$(printf 'False\n%s/rules/drsg.rules: kit settings missing or outdated; run setup.sh --project %s --codex' "$CX" "$P")"
check "S3 a plain setup repairs it" "$(setup; ls "$CX/rules")" "$(printf '0\ndrsg.rules')"
rm "$HOME/.claude/AGENT-EFFICIENCY.md"
printf 'old\n' >"$HOME/.drsg-memory/claude/AGENT-EFFICIENCY.md"
check "S3 --no-skills refreshes the Codex rules too" \
  "$(setup --no-skills; ls "$HOME/.claude/AGENT-EFFICIENCY.md" 2>/dev/null; diff -r "$REPO/claude" "$HOME/.drsg-memory/claude"; grep -c '^# Agent 执行效率' "$CX/AGENTS.md")" "$(printf '0\n1')"
echo old >"$CX/rules/drsg.rules"
check "S4 --project alone keeps and updates it" "$(setup --project "$P"; agents; grep -c old "$CX/rules/drsg.rules")" \
  "$(printf '0\nagents set up for %s: Claude Code, Codex\n0' "$P")"
# A second agent, added the way the table says: one line and one script.
sed -i "s/^dsh|dsh|/zed|Zed|zed_config.py|look at it\n&/" "$KIT/setup.sh"
printf '%s\n' 'import os, sys' 'log = os.path.expanduser("~/zed")' 'on = os.path.exists(log + ".on")' \
  'if sys.argv[1] == "uses": sys.exit(not on)' 'open(log, "a").write(" ".join(sys.argv[1:]) + "\n")' \
  'if sys.argv[1] == "on": open(log + ".on", "w").close()' 'if sys.argv[1] == "off": os.unlink(log + ".on")' >"$KIT/tools/zed_config.py"
check "S6 two agents in one command" "$(setup --project "$P" --zed --codex; agents; cat "$HOME/zed"; grep -c '^   next: look at it$' "$T/out")" \
  "$(printf '0\nagents set up for %s: Claude Code, Codex, Zed\non %s\n1' "$P" "$P")"
rm "$HOME/zed"
check "S6 turning one off leaves the other" "$(setup --project "$P" --no-codex; agents; cat "$HOME/zed")" \
  "$(printf '0\nagents set up for %s: Claude Code, Zed\nrefresh' "$P")"
check "S6 and one on, one off" "$(setup --project "$P" --codex --no-zed; agents)" "$(printf '0\nagents set up for %s: Claude Code, Codex' "$P")"
rm "$HOME/zed"
footer() { grep -c '^status_line_provider = { server = "drsg-statusline", tool = "statusline" }$' "$CX/config.toml"; }
check "S7 no lane in the status line by itself" "$(footer)" 0
check "S7 --lane-statusline" "$(setup --lane-statusline; footer)" "$(printf '0\n1')"
check "S7 kept without the option" "$(setup; footer)" "$(printf '0\n1')"
setup --project "$P" --no-codex >/dev/null
check "S7 with --codex in the same command" "$(setup --project "$P" --codex --lane-statusline; footer)" "$(printf '0\n1')"
check "S5 --no-codex" "$(setup --project "$P" --no-codex; agents)" "$(printf '0\nagents set up for %s: Claude Code' "$P")"
check "S5 no shell line is left" "$(ls "$HOME/.bashrc" 2>/dev/null)" ""
check "S5 the project is as before" "$(find "$P" -type f)" "$P/.drsg/env"
check "S5 leaves only Codex's own trust records" \
  "$(find "$CX" "$HOME/.agents" "$HOME/.drsg-memory/codex.json" ! -type d 2>/dev/null; grep -vE '^(\[hooks\.state\.|trusted_hash|$)' "$CX/config.toml")" \
  "$CX/config.toml"

# D: dsh, with stand-ins for dsh and node
DSH="$HOME/.dsh/cordis.patch.yml"
dsh_layer() {
  PATH="$T/bin:/usr/bin:/bin" python3 "$TOOLS/audit_deployment.py" --project "$P" --repo "$REPO" --json |
    python3 -c 'import json,sys; [print(l["ok"], *l["details"], sep="\n") for l in json.load(sys.stdin)["layers"] if l["name"] == "L2c: dsh"]'
}
check "D1 dsh is not installed" "$(setup --project "$P" --dsh; tail -n 1 "$T/out"; ls "$HOME/.dsh" 2>/dev/null)" \
  "$(printf '1\nERROR: nothing was set up for dsh: dsh is not installed; install it with: npm install -g @deepseek-ai/dsh@0.3.0-rc.5')"
mkdir "$T/bin"
printf '#!/bin/sh\necho 0.3.0-rc.5\n' >"$T/bin/dsh"; printf '#!/bin/sh\necho v24.22.3\n' >"$T/bin/node"; chmod +x "$T/bin/"*
check "D2 a plain setup writes nothing for dsh" "$(setup --project "$P"; ls "$HOME/.dsh" 2>/dev/null; dsh_layer)" 0
check "D2 --dsh with --codex" "$(setup --project "$P" --dsh --codex; agents)" "$(printf '0\nagents set up for %s: Claude Code, Codex, dsh' "$P")"
check "D2 the installed copy is used" "$(grep -c "\"$TOOLS/dsh-plugin.mjs\"" "$DSH")" 1
check "D2 what is left to do" "$(grep -c '^   next: start dsh web in that project$' "$T/out")" 1
check "D2 the audit line" "$(dsh_layer)" "$(printf 'True\ndsh configuration in place for 1 project(s)')"
sed -i 's/codegraph-router/old/' "$DSH"
check "D3 the audit sees an old block" "$(dsh_layer)" "$(printf 'False\n%s: kit settings missing or outdated; run setup.sh --project %s --dsh' "$DSH" "$P")"
check "D3 a plain setup repairs it" "$(setup; dsh_layer)" "$(printf '0\nTrue\ndsh configuration in place for 1 project(s)')"
check "D4 --no-codex leaves dsh and the skills" "$(setup --project "$P" --no-codex; agents; ls "$HOME/.agents/skills" | wc -l | tr -d ' ')" \
  "$(printf '0\nagents set up for %s: Claude Code, dsh\n3' "$P")"
check "D4 --no-dsh leaves nothing" "$(setup --project "$P" --no-dsh; agents; find "$HOME/.dsh" "$HOME/.agents" "$HOME/.drsg-memory/dsh.json" ! -type d 2>/dev/null)" \
  "$(printf '0\nagents set up for %s: Claude Code' "$P")"
echo "PASS $OK/$RAN"
[ "$OK" -eq "$RAN" ]
