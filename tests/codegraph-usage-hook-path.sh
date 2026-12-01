#!/usr/bin/env bash
# codegraph-hub-setup.sh --usage-report must leave exactly one Stop hook that
# points at this machine's drsg-usage-report, even when settings.local.json
# was copied from a machine whose home directory differs.
set -u
unset DRSG_EVENT_LANES

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../tools/codegraph-hub-setup.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
check() {
  if [ "$1" = ok ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $2"; fi
}

MEM="$TMP/mem"
mkdir -p "$MEM/tools" "$TMP/home"
printf '#!/bin/sh\nexit 0\n' > "$MEM/tools/drsg-usage-report"
chmod +x "$MEM/tools/drsg-usage-report"
WANT="$MEM/tools/drsg-usage-report"
STALE="/old-machine/.drsg-memory/tools/drsg-usage-report"

setup() {
  HOME="$TMP/home" DRSG_MEM_DIR="$MEM" bash "$SCRIPT" --usage-report "$1" 2>&1
}

# Prints: <number of usage-report hooks> <their commands joined by |>
usage_hooks() {
  python3 - "$1/.claude/settings.local.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
cmds = [h.get("command", "") for g in data.get("hooks", {}).get("Stop", [])
        for h in g.get("hooks", []) if h.get("command", "").endswith("drsg-usage-report")]
print(len(cmds), "|".join(cmds))
PY
}

# 1. A project without settings gets the hook.
dir="$TMP/fresh"; mkdir -p "$dir"
out="$(setup "$dir")"; rc=$?
[ "$rc" -eq 0 ] && check ok "" || check bad "fresh: exit $rc: $out"
[ "$(usage_hooks "$dir")" = "1 $WANT" ] && check ok "" || check bad "fresh: hooks = $(usage_hooks "$dir")"

# 2. A path from another machine is repointed; everything else is kept.
dir="$TMP/copied"; mkdir -p "$dir/.claude"
cat > "$dir/.claude/settings.local.json" <<EOF
{"permissions": {"allow": ["Bash(ls:*)"]},
 "hooks": {"Stop": [
   {"hooks": [{"command": "$STALE", "timeout": 20, "type": "command"}]},
   {"hooks": [{"command": "echo keep-me", "type": "command"}]}]}}
EOF
out="$(setup "$dir")"; rc=$?
[ "$rc" -eq 0 ] && check ok "" || check bad "copied: exit $rc: $out"
[ "$(usage_hooks "$dir")" = "1 $WANT" ] && check ok "" || check bad "copied: stale path kept or duplicated: $(usage_hooks "$dir")"
case "$out" in *"Stop hook path updated: $STALE -> $WANT"*) check ok "" ;; *) check bad "copied: no update notice: $out" ;; esac
python3 - "$dir/.claude/settings.local.json" <<'PY' && check ok "" || check bad "copied: other settings or hook fields were lost"
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
stop = d["hooks"]["Stop"]
assert d["permissions"] == {"allow": ["Bash(ls:*)"]}
assert stop[0]["hooks"][0]["timeout"] == 20 and stop[0]["hooks"][0]["type"] == "command"
assert stop[1]["hooks"][0]["command"] == "echo keep-me"
assert len(stop) == 2
PY

# 3. A correct registration is left alone.
cp "$dir/.claude/settings.local.json" "$TMP/before.json"
out="$(setup "$dir")"; rc=$?
[ "$rc" -eq 0 ] && check ok "" || check bad "rerun: exit $rc: $out"
case "$out" in *"Stop hook already registered"*) check ok "" ;; *) check bad "rerun: not reported as registered: $out" ;; esac
cmp -s "$TMP/before.json" "$dir/.claude/settings.local.json" && check ok "" || check bad "rerun: settings changed"

echo "PASS $pass/$((pass + fail))"
[ "$fail" -eq 0 ]
