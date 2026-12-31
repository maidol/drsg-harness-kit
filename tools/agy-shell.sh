# agy-shell.sh — makes a plain `agy` able to receive Events.
#
# Sourced from ~/.bashrc (`setup.sh --project DIR --antigravity` adds the line), it
# defines a shell function `agy`. agy_launch.py decides what a window gets in a
# project that uses the kit; everything else runs as typed. `command agy` skips it.
# AGY_PICK_LANES=0 skips the lane menu once.
# bash only. The keyword form also works when `agy` is an alias.

function agy {
  local launcher
  launcher="$(dirname -- "${BASH_SOURCE[0]}")/agy_launch.py"
  if [ -f "$launcher" ] && command -v python3 >/dev/null; then
    python3 "$launcher" "$@"
  else
    command agy "$@"
  fi
}
