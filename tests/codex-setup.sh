#!/usr/bin/env bash
# setup.sh --codex / --no-codex and the audit's Codex layer, in a private HOME.
# The last line is "PASS n/n".
set -u
unset CLAUDE_CONFIG_DIR CLAUDE_SKILLS_DIR CLAUDE_PROJECT_DIR CODEX_HOME DRSG_MEM_DIR DRSG_MEM_ADDR
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$T"' EXIT
export HOME="$T/home" PYTHONDONTWRITEBYTECODE=1
P="$T/proj"; CX="$HOME/.codex"; TOOLS="$HOME/.drsg-memory/tools"
mkdir -p "$HOME" "$P/.drsg"; touch "$P/.drsg/env"
RAN=0; OK=0
check() { RAN=$((RAN+1)); if [ "$2" = "$3" ]; then OK=$((OK+1)); echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; fi; }
setup() { PATH="/usr/bin:/bin" bash "$REPO/setup.sh" "$@" >"$T/out" 2>&1; echo $?; }
codex_layer() {   # [tools directory to run the audit from]
  python3 "${1:-$TOOLS}/audit_deployment.py" --project "$P" --repo "$REPO" --json |
    python3 -c 'import json,sys; [print(l["ok"], *l["details"], sep="\n") for l in json.load(sys.stdin)["layers"] if l["name"] == "L2b: Codex"]'
}

check "S1 a plain setup" "$(setup)" 0
check "S1 leaves Codex alone" "$(ls -d "$CX" "$HOME/.agents" "$HOME/.drsg-memory/codex.json" 2>/dev/null)" ""
check "S1 no audit layer without a Codex project" "$(codex_layer)" ""
check "S2 --codex" "$(setup --codex "$P")" 0
check "S2 says what is left to do" \
  "$(grep -c '^   next: start codex in that project and trust the hooks it lists; until then no guard runs$' "$T/out")" 1
check "S2 hooks run the deployed copy" "$(grep -c "python3 $TOOLS/codex-hook.py" "$CX/hooks.json")" 3
check "S2 both rule files reach Codex" "$(grep -cE '^# (Agent 执行效率|主分支工作流)' "$CX/AGENTS.md")" 2
check "S2 the rule files, from the installed sources" "$(cd "$CX/drsg" 2>/dev/null && ls)" \
  "$(printf 'AGENT-EFFICIENCY-OPERATIONS.md\nAGENT-EFFICIENCY-TESTING.md\nCROSS-PROJECT-EXECUTION.md')"
check "S2 the sources are the kit's" "$(diff -r "$REPO/claude" "$HOME/.drsg-memory/claude" 2>&1)" ""
check "S2 the project's AGENTS.md" "$(grep -c '^## Cross-project Events$' "$P/AGENTS.md" 2>/dev/null)" 1
check "S2 the audit line" "$(codex_layer)" "$(printf 'False\nCodex hooks not trusted: SessionStart, UserPromptSubmit, PreToolUse; start codex and trust them (codex exec skips untrusted hooks silently)')"
for event in session_start user_prompt_submit pre_tool_use; do
  printf '\n[hooks.state."%s/hooks.json:%s:0:0"]\ntrusted_hash = "sha256:x"\n' "$CX" "$event" >>"$CX/config.toml"
done
for from in "$TOOLS" "$REPO/tools"; do
  check "S2 all in place, audited from $(basename "$(dirname "$from")")" "$(codex_layer "$from")" \
    "$(printf 'True\nCodex configuration in place for 1 project(s)')"
done
rm "$CX/rules/drsg.rules"
check "S3 the audit names the missing file" "$(codex_layer)" \
  "$(printf 'False\n%s/rules/drsg.rules: kit settings missing or outdated; run setup.sh --codex %s' "$CX" "$P")"
check "S3 a plain setup repairs it" "$(setup; ls "$CX/rules")" "$(printf '0\ndrsg.rules')"
rm "$HOME/.claude/AGENT-EFFICIENCY.md"
printf 'old\n' >"$HOME/.drsg-memory/claude/AGENT-EFFICIENCY.md"
check "S3 --no-skills refreshes the Codex rules too" \
  "$(setup --no-skills; ls "$HOME/.claude/AGENT-EFFICIENCY.md" 2>/dev/null; diff -r "$REPO/claude" "$HOME/.drsg-memory/claude"; grep -c '^# Agent 执行效率' "$CX/AGENTS.md")" "$(printf '0\n1')"
check "S4 not with --all-projects" "$(setup --all-projects --codex "$P"; cat "$T/out")" \
  "$(printf '1\nERROR: --all-projects cannot be combined with --codex or --no-codex')"
check "S4 a project without the memory layer" "$(setup --codex "$T"; grep ERROR "$T/out")" \
  "$(printf '1\nERROR: %s has no memory layer yet; run setup.sh --project first' "$T")"
check "S5 --no-codex" "$(setup --no-codex "$P")" 0
check "S5 the project is as before" "$(find "$P" -type f)" "$P/.drsg/env"
check "S5 leaves only Codex's own trust records" \
  "$(find "$CX" "$HOME/.agents" "$HOME/.drsg-memory/codex.json" ! -type d 2>/dev/null; grep -vE '^(\[hooks\.state\.|trusted_hash|$)' "$CX/config.toml")" \
  "$CX/config.toml"
echo "PASS $OK/$RAN"
[ "$OK" -eq "$RAN" ]
