#!/usr/bin/env bash
# Mutations for the background-session lane rules: each runs the whole of
# bg-session-lanes.sh against a mutated copy of tools/ and names the sections
# that must turn red — no other may.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
KILLED=0; BAD=0

if ! bash "$HERE/bg-session-lanes.sh" >"$T/control.out" 2>&1; then
  printf 'MUTATION NOT RUN (unmutated test failed)\n'
  exit 1
fi

run() {   # $1 = name, $2 = expected red sections, then (file, old, new) triples
  local name=$1 want=$2 got; shift 2
  rm -rf "$T/tools"; cp -r "$REPO/tools" "$T/tools"
  if ! python3 - "$T/tools" "$@" <<'PY'
import sys
root, *rest = sys.argv[1:]
files = {"event": "event.py", "hook": "templates/hooks/drsg_hook_common.py"}
for name, old, new in zip(rest[::3], rest[1::3], rest[2::3]):
    path = root + "/" + files[name]
    text = open(path, encoding="utf-8").read()
    if text.count(old) != 1:
        raise SystemExit("mutation target not unique: " + old)
    open(path, "w", encoding="utf-8").write(text.replace(old, new, 1))
PY
  then
    printf 'MUTATION NOT RUN %s\n' "$name"; BAD=$((BAD+1)); return
  fi
  TOOLS="$T/tools" bash "$HERE/bg-session-lanes.sh" >"$T/$name.out" 2>&1
  got=$(sed -n 's/^FAIL \(T[0-9]*\) .*/\1/p' "$T/$name.out" | sort -u -V | tr '\n' ' ' | sed 's/ $//')
  if [ "$got" = "$want" ]; then
    printf 'killed %s (red: %s)\n' "$name" "$got"; KILLED=$((KILLED+1))
  else
    printf 'WRONG %s: red sections "%s", want "%s"\n' "$name" "$got" "$want"; BAD=$((BAD+1))
  fi
}

BG='if b"--bg-spare" not in argv and b"--bg-pty-host" not in argv:'
ENV_EVENT='    if b"--bg-spare" not in argv and b"--bg-pty-host" not in argv:'
run proc-environment "T1 T2 T3 T5 T6 T7 T8" event "$BG" 'if True:' hook "$BG" 'if True:'
run event-reader-old-channel "T1 T2 T3 T5 T6 T7 T8" event "$ENV_EVENT" '    if True:'
run hook-reader-old-channel "T1 T3 T5 T6 T7 T8" hook "$ENV_EVENT" '    if True:'
run no-source-note "T1 T5 T7" hook 'shown_lanes += "（后台会话：%s）" % note' 'pass'
run no-inherit-check "T5" \
  event 'if own == _environ_value(pid, BG_LANES_ENV):' 'if own is None:' \
  hook 'elif own == _environ_value(pid, "DRSG_BG_LANES"):' 'elif False:'
run no-pid-check "T7" \
  event 'if pid != _claude_process()[0]:' 'if False:' \
  hook 'if pid != _claude_pid():' 'if False:'
run foreground-treated-as-background "T8 T9" \
  event "$BG" 'if False:' hook "$BG" 'if False:'

printf 'PASS %d/%d\n' "$KILLED" "$((KILLED+BAD))"
[ "$BAD" -eq 0 ] && [ "$KILLED" -eq 7 ]
