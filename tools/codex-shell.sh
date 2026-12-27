# codex-shell.sh — makes a plain `codex` able to receive Events.
#
# Sourced from ~/.bashrc (`setup.sh --project DIR --codex` adds the line), it
# defines a shell function `codex`. codex_launch.py decides what an interactive
# start gets in a project that uses the kit; everything else runs as typed.
# `command codex` skips it. CODEX_PICK_LANES=0 skips the lane menu once.
# bash only. The keyword form also works when `codex` is an alias.

function codex {
  local launcher
  launcher="$(dirname -- "${BASH_SOURCE[0]}")/codex_launch.py"
  if [ -f "$launcher" ] && command -v python3 >/dev/null; then
    python3 "$launcher" "$@"
  else
    command codex "$@"
  fi
}
