#!/usr/bin/env bash
# Mutations for the status line label: each runs the whole of lane-label.sh
# against a mutated copy and names the sections that must turn red — no other may.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
KILLED=0; BAD=0

if ! bash "$HERE/lane-label.sh" >"$T/control.out" 2>&1; then
  printf 'MUTATION NOT RUN (unmutated test failed)\n'
  exit 1
fi

run() {   # $1 = name, $2 = expected red sections, then (file, old, new) triples
  local name=$1 want=$2 got; shift 2
  rm -rf "$T/tools"; cp -r "$REPO/tools" "$T/tools"; cp "$REPO/setup.sh" "$T/setup.sh"
  if ! python3 - "$T" "$@" <<'PY'
import sys
root, *rest = sys.argv[1:]
files = {"label": "tools/lane-label.py", "config": "tools/lane-statusline-config.sh", "setup": "setup.sh"}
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
  TOOLS="$T/tools" SETUP="$T/setup.sh" bash "$HERE/lane-label.sh" >"$T/$name.out" 2>&1
  got=$(sed -n 's/^FAIL \(T[0-9]*\) .*/\1/p' "$T/$name.out" | sort -u -V | tr '\n' ' ' | sed 's/ $//')
  if [ "$got" = "$want" ]; then
    printf 'killed %s (red: %s)\n' "$name" "$got"; KILLED=$((KILLED+1))
  else
    printf 'WRONG %s: red sections "%s", want "%s"\n' "$name" "$got" "$want"; BAD=$((BAD+1))
  fi
}

run own-environment "T1 T2 T4" label 'lanes, note = hook._hook_lane_source(pid)' \
  'lanes, note = hook._lane_list(os.environ.get("DRSG_EVENT_LANES")), hook._hook_lane_source(pid)[1]'
run cannot-tell-by-other-wording "T3" label 'note.startswith("认不出")' '"按默认车道" in note'
run no-readability-check "T5" label '("cmdline", "environ")' '("cmdline",)'
run no-script-fallback "T5" label 'except Exception:' 'except ZeroDivisionError:'
run no-shell-fallback "T5" \
  config "STANDALONE = LABEL + ' 2>/dev/null || printf \"lane:?\"'" "STANDALONE = LABEL + ' 2>/dev/null'" \
  config "LABEL + ' --json 2>/dev/null || printf \"{\\\\\"label\\\\\":\\\\\"lane:?\\\\\"}\"'" "LABEL + ' --json 2>/dev/null'"
run forgets-standalone "T6" \
  config 'command == LEGACY_STANDALONE or (base' 'False or (base' \
  config 'elif command == LEGACY_STANDALONE:' 'elif False:' \
  config 'command in (STANDALONE, LEGACY_STANDALONE)' 'command == STANDALONE'
run forgets-suffix "T7 T10" config '(SUFFIX, LEGACY_SUFFIX, OLD_SUFFIX)' '(SUFFIX, OLD_SUFFIX)'
run forgets-handwritten "T8" config '(SUFFIX, LEGACY_SUFFIX, OLD_SUFFIX)' '(SUFFIX, LEGACY_SUFFIX)'
run setup-never-upgrades "T10 T11" setup '"$TOOLS/lane-statusline-config.sh" upgrade ||' 'true ||'
run setup-stops-on-failure "T11" setup '"$TOOLS/lane-statusline-config.sh" upgrade ||
    echo' '"$TOOLS/lane-statusline-config.sh" upgrade
    echo'

printf 'PASS %d/%d\n' "$KILLED" "$((KILLED+BAD))"
[ "$BAD" -eq 0 ] && [ "$KILLED" -eq 10 ]
