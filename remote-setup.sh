#!/usr/bin/env bash
# remote-setup.sh — set this machine up, in one command, for a reviewer on another one:
# the SSH tunnel to the shared memory (and its repair), the projects with their agents,
# and the code graphs, shared with the other machine. README.md, "Reviewer and executor
# on two machines", has the same steps one by one.
#
# Everything that has to be in place is checked first, and nothing is changed until it
# is. When a later step fails, run the same command again: what is done stays as it is.
# Run it again also to add a project or an agent.
#
# Usage: remote-setup.sh --hub HOST --name NAME [options] DIR...
#        remote-setup.sh --check
#
#   --hub HOST        SSH name of the machine that runs the memory daemon; it has to
#                     work without a password
#   --name NAME       name of this machine in the memory, for good: lower-case letters,
#                     digits, dots, dashes, underscores. Needed the first time only
#   --again           NAME is known to the hub: this is that machine, reinstalled
#   --codex --antigravity --dsh
#                     also set the projects up for these agents; Claude Code always is
#   --allow-commits   let agents here commit once when the reviewer authorizes it: takes
#                     the reviewer from the hub's ~/.drsg-memory/commit-auth.json, and the
#                     sections "Git 提交身份" and "跨项目提交授权例外" of its
#                     ~/.claude/CLAUDE.md into the user rules here. Copied once, not kept
#                     in step
#   --no-graph        no code graphs; they are made and shared with the hub otherwise
#   --diff-only       the code has to stay on this machine: reviewers get diffs only
#   --check           show the state; changes nothing
#   DIR...            the projects, each the top directory of a Git repository
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MEM="${DRSG_MEM_DIR:-$HOME/.drsg-memory}"
UNITS="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
PORT="${DRSG_TUNNEL_PORT:-7700}"                        # the variable: tests only
USERNS="${AGY_USERNS_FILE:-/proc/sys/kernel/apparmor_restrict_unprivileged_userns}"   # likewise
SSH_BIN="${DRSG_TUNNEL_SSH:-/usr/bin/ssh}"              # likewise
APPARMOR="${AGY_APPARMOR_FILE:-/etc/apparmor.d/agy}"    # likewise
SECTIONS=("Git 提交身份" "跨项目提交授权例外")
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10)
PATH="$HOME/.local/bin:$PATH"                           # where drsg and the agents install themselves

HUB=""; NAME=""; AGAIN=""; AGENTS=(); COMMITS=0; GRAPH=1; DIFF=0; CHECK=0; DIRS=()
usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"; }
die() { echo "ERROR: $*" >&2; exit 1; }
while [ $# -gt 0 ]; do
  case "$1" in
    --hub) HUB="${2:?--hub needs the SSH name of the other machine}"; shift 2 ;;
    --name) NAME="${2:?--name needs a name}"; shift 2 ;;
    --again) AGAIN=--again; shift ;;
    --codex|--antigravity|--dsh) AGENTS+=("$1"); shift ;;
    --allow-commits) COMMITS=1; shift ;;
    --no-graph) GRAPH=0; shift ;;
    --diff-only) DIFF=1; shift ;;
    --check) CHECK=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option $1; see --help" ;;
    *) DIRS+=("$1"); shift ;;
  esac
done
with() { [[ " ${AGENTS[*]-} " == *" --$1 "* ]]; }
joined_as() { sed -n 's/^DRSG_HOST=//p' "$MEM/env" 2>/dev/null || true; }
on_its_own() { grep -qx 'DRSG_LOCAL=1' "$MEM/env" 2>/dev/null; }
reviewer_in() { python3 -c 'import json, sys
try: print(json.load(sys.stdin)["reviewer"])
except (ValueError, KeyError, TypeError): pass'; }

state() {
  local bad=0
  # On its own memory (remote.py use local) the tunnels are closed on purpose.
  if ! on_its_own; then
    echo "== tunnels"
    python3 "$HERE/tools/tunnel-watch.py" check || bad=1
  fi
  echo "== shared memory"
  python3 "$HERE/tools/remote.py" status || bad=1
  echo "== installation"
  { "$MEM/tools/install.sh" --audit 2>&1 || true; } | grep -E 'DRIFT|FAIL|note:|Audit Result' || bad=1
  return "$bad"
}
if [ "$CHECK" -eq 1 ]; then state; exit; fi

# ---- 1. everything that has to be in place; changes nothing --------------------
PROBLEMS=()
problem() { PROBLEMS+=("$*"); }
[ "$(uname -s)" = Linux ] || problem "Linux only"
[ "$(id -u)" != 0 ] || problem "run it as the user who works here, without sudo; it calls sudo itself where needed"
for tool in git python3 curl ssh systemctl loginctl; do
  command -v "$tool" >/dev/null || problem "$tool is not installed"
done
[ -x "$SSH_BIN" ] || problem "there is no $SSH_BIN"
systemctl --user show-environment >/dev/null 2>&1 ||
  problem "systemctl --user does not work here; log in as this user directly or over SSH, not with su"

JOINED="$(joined_as)"
! on_its_own || problem "this machine works for a reviewer of its own now; run $MEM/tools/remote.py use hub first, or ./setup.sh --project DIR to add a project here"
if [ -n "$JOINED" ]; then
  [ -z "$NAME" ] || [ "$NAME" = "$JOINED" ] || problem "this machine already joined as $JOINED; its name cannot be changed to $NAME"
  NAME="$JOINED"
elif [ -e "$MEM/memory.drsg" ]; then
  problem "this machine has a memory daemon of its own ($MEM); it is left alone. Move that directory away first"
elif [ -z "$NAME" ]; then
  problem "--name is needed the first time"
elif ! [[ "$NAME" =~ ^[a-z0-9][a-z0-9._-]*$ ]] || [ "$NAME" = hub ]; then
  problem "--name is lower-case letters, digits, dots, dashes and underscores, and not hub"
fi

for agent in codex:codex antigravity:agy dsh:dsh; do
  ! with "${agent%:*}" || command -v "${agent#*:}" >/dev/null || problem "${agent#*:} is not installed (--${agent%:*})"
done

[ "${#DIRS[@]}" -gt 0 ] || problem "name at least one project directory"
for i in "${!DIRS[@]}"; do
  dir="$(realpath -e -- "${DIRS[$i]}" 2>/dev/null)" || { problem "no directory ${DIRS[$i]}"; continue; }
  DIRS[i]="$dir"
  [ "$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" = "$dir" ] ||
    { problem "$dir is not the top directory of a Git repository"; continue; }
  if [ "$COMMITS" -eq 1 ]; then
    { git -C "$dir" config user.name && git -C "$dir" config user.email; } >/dev/null ||
      problem "$dir has no Git identity; set user.name and user.email"
  fi
done

command_for() { echo "$SSH_BIN -N -o BatchMode=yes -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 $* $HUB"; }
MAIN="$UNITS/drsg-tunnel.service"
if [ -z "$HUB" ]; then
  problem "--hub is needed"
elif ! [[ "$HUB" =~ ^[A-Za-z0-9_][A-Za-z0-9._@-]*$ ]]; then
  problem "--hub is an SSH name, as in ssh NAME"
else
  if [ -e "$MAIN" ]; then
    grep -qxF "ExecStart=$(command_for -L "$PORT:127.0.0.1:7700")" "$MAIN" ||
      problem "$MAIN is another tunnel than the one this would write; it is left alone"
  elif (: <"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then
    problem "something else already listens on port $PORT here, perhaps a tunnel opened by hand; stop it first"
  fi
  if ! "${SSH[@]}" "$HUB" true </dev/null; then
    problem "ssh $HUB does not work without a password; the first time, log in by hand to confirm the host key"
  else
    "${SSH[@]}" "$HUB" "grep -q '^DRSG_TOKEN=.' ~/.drsg-memory/env" </dev/null 2>/dev/null ||
      problem "$HUB has no memory daemon; run setup.sh there first"
    if [ "$COMMITS" -eq 1 ]; then
      REVIEWER="$("${SSH[@]}" "$HUB" 'cat ~/.drsg-memory/commit-auth.json' </dev/null 2>/dev/null | reviewer_in)" || true
      [ -n "$REVIEWER" ] || problem "$HUB names no reviewer in ~/.drsg-memory/commit-auth.json"
      if [ -e "$MEM/commit-auth.json" ] && [ "$(reviewer_in <"$MEM/commit-auth.json")" != "$REVIEWER" ]; then
        problem "$MEM/commit-auth.json names another reviewer than $HUB does; it is left alone"
      fi
      TEXTS=()
      RULES="$("${SSH[@]}" "$HUB" 'cat ~/.claude/CLAUDE.md' </dev/null 2>/dev/null)" || true
      for title in "${SECTIONS[@]}"; do
        text="$(awk -v title="## $title" '/^```/{code = !code} !code && /^##? /{on = ($0 == title)} !code && /^<!--/{on = 0} on' <<<"$RULES")"
        [ -n "$text" ] || problem "$HUB has no section \"$title\" in ~/.claude/CLAUDE.md"
        TEXTS+=("$text")
      done
    fi
  fi
fi
if [ "${#PROBLEMS[@]}" -gt 0 ]; then
  printf 'ERROR: %s\n' "${PROBLEMS[@]}" >&2
  echo "nothing was changed" >&2
  exit 1
fi

# ---- 2. what needs sudo, so that nobody has to wait for the question -----------
ME="$(id -un)"
if [ "$(loginctl show-user "$ME" -p Linger --value 2>/dev/null)" != yes ]; then
  echo "== keep this user's services running after logout (sudo)"
  sudo loginctl enable-linger "$ME"
fi
if with antigravity && [ "$(cat "$USERNS" 2>/dev/null)" = 1 ] && [ ! -e "$APPARMOR" ]; then
  echo "== let agy make its sandbox, which its auto mode needs (sudo)"
  printf 'abi <abi/4.0>,\ninclude <tunables/global>\n\nprofile agy %s flags=(unconfined) {\n  userns,\n  include if exists <local/agy>\n}\n' \
    "$(readlink -f "$(type -P agy)")" | sudo tee "$APPARMOR" >/dev/null
  sudo apparmor_parser -r "$APPARMOR"
fi

# ---- 3. the tunnel and the shared memory ---------------------------------------
# service NAME ABOUT FORWARD...: writes, starts and enables it; one that runs as written is left alone.
service() {
  local unit="${1%.service}.service" about="$2" text; shift 2
  text="$(printf '%s\n' "[Unit]" "Description=$about" "[Service]" "ExecStart=$(command_for "$@")" \
    "Restart=always" "RestartSec=10" "[Install]" "WantedBy=default.target")"
  if ! grep -qxF "ExecStart=$(command_for "$@")" "$UNITS/$unit" 2>/dev/null; then
    mkdir -p "$UNITS"
    printf '%s\n' "$text" >"$UNITS/$unit"
    systemctl --user daemon-reload
    systemctl --user stop "$unit" 2>/dev/null || true
  fi
  systemctl --user enable "$unit" 2>/dev/null
  systemctl --user is-active --quiet "$unit" || systemctl --user start "$unit"
}
echo "== tunnel to $HUB"
service drsg-tunnel "SSH tunnel to the shared memory daemon" -L "$PORT:127.0.0.1:7700"
for try in $(seq 1 30); do
  ! curl -sf -m 2 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 || break
  [ "$try" -lt 30 ] || die "no answer through the tunnel; see journalctl --user -u drsg-tunnel -n 20"
  sleep 0.5
done
if [ -z "$JOINED" ]; then       # the token goes through the pipe and is not shown
  "${SSH[@]}" "$HUB" "sed -n 's/^DRSG_TOKEN=//p' ~/.drsg-memory/env" </dev/null |
    python3 "$HERE/tools/remote.py" join "$NAME" --addr "127.0.0.1:$PORT" ${AGAIN:+"$AGAIN"}
fi

# ---- 4. the projects -----------------------------------------------------------
for dir in "${DIRS[@]}"; do
  echo "== project $dir"
  # Plans and receipts stay in the project: only files there go along with an Event.
  "$HERE/setup.sh" --no-superpowers-docs "$dir"
  "$HERE/setup.sh" --project "$dir" ${AGENTS[@]+"${AGENTS[@]}"}
  [ "$DIFF" -eq 0 ] || git -C "$dir" config drsg.candidate diff
done

# ---- 5. commits on the reviewer's authorization --------------------------------
if [ "$COMMITS" -eq 1 ]; then
  echo "== commits authorized by $REVIEWER"
  [ -e "$MEM/commit-auth.json" ] ||
    python3 -c 'import json, sys; print(json.dumps({"reviewer": sys.argv[1]}, ensure_ascii=False))' "$REVIEWER" >"$MEM/commit-auth.json"
  files=("${CLAUDE_CONFIG_DIR:-$HOME/.claude}/CLAUDE.md")
  ! with codex || files+=("${CODEX_HOME:-$HOME/.codex}/AGENTS.md")
  ! with antigravity || files+=("$HOME/.gemini/AGENTS.md")
  ! with dsh || files+=("${DSH_HOME:-$HOME/.dsh}/AGENTS.md")
  for file in "${files[@]}"; do
    for i in "${!SECTIONS[@]}"; do
      if grep -qxF "## ${SECTIONS[$i]}" "$file" 2>/dev/null; then continue; fi
      mkdir -p "$(dirname "$file")"
      printf '\n%s\n' "${TEXTS[$i]}" >>"$file"
      echo "   \"${SECTIONS[$i]}\" -> $file"
    done
  done
fi

# ---- 6. the code graphs --------------------------------------------------------
NOTES=()
# plugins DIR: installs what the files there need; 1 when no plugin reads any of them.
plugins() {
  local dir="$1" files name pattern usable=1 added=0
  files="$(git -C "$dir" ls-files)"
  while read -r name pattern; do
    grep -qE "\.($pattern)\$" <<<"$files" || continue
    if ! grep -qE "^$name " <<<"$(drsg plugin list 2>/dev/null)"; then
      if ! drsg plugin install "$name"; then
        NOTES+=("$dir: the code graph plugin $name could not be installed; its files are not in the graph")
        continue
      fi
      added=1
    fi
    usable=0
  done <<'LIST'
go go
py py|pyi|pyw
rust rs
ts ts|tsx|mts|cts|js|jsx|mjs|cjs
sql sql
web html|htm|css
LIST
  # A daemon that has read the files without the plugin does not read them again by itself.
  if [ "$added" -eq 1 ] && [ -e "$dir/graph.drsg" ]; then
    "$MEM/tools/codegraph.sh" restart --dir "$dir" --force || die "the code graph of $dir was not rebuilt"
  fi
  return "$usable"
}
if [ "$GRAPH" -eq 1 ]; then
  command -v drsg >/dev/null || "$HERE/install-drsg.sh"
  for dir in "${DIRS[@]}"; do
    echo "== code graph of $dir"
    if ! plugins "$dir"; then
      NOTES+=("$dir: no code graph, no plugin reads its files")
      continue
    fi
    "$HERE/setup.sh" --repo "$dir" --bin "$(command -v drsg)"
    shared="$(python3 "$HERE/tools/remote.py" share-graph "$dir" --to "$HUB")"
    echo "$shared"
    forward="$(sed -n 's/^keep this tunnel open here: .* -R \([0-9.:]*\) .*/\1/p' <<<"$shared")"
    [ -n "$forward" ] || die "share-graph named no tunnel"
    # The port on the hub belongs to this repository: a tunnel that has it is this one.
    far="$(cut -d: -f2 <<<"$forward")"
    unit="$(grep -lE -- " -R 127\.0\.0\.1:$far:" "$UNITS"/drsg-*tunnel*.service 2>/dev/null | head -n1)" || true
    unit="${unit##*/}"
    service "${unit:-drsg-graph-tunnel-$far.service}" "SSH tunnel for the code graph of $dir" -R "$forward"
  done
fi
python3 "$MEM/tools/tunnel-watch.py" install      # the installed copy: this directory may go away

# ---- 7. the state, and what only the user can do -------------------------------
for _ in 1 2 3 4 5; do          # a tunnel that was just opened may still be logging in
  ! python3 "$HERE/tools/tunnel-watch.py" check >/dev/null 2>&1 || break
  sleep 2
done
echo
state || NOTES+=("something above does not work yet; $0 --check shows it again")
echo
echo "this machine is set up; the other one reaches its projects as:"
printf "  $NAME:%s\n" "${DIRS[@]}"
echo
echo "once, if you have not done it yet:"
echo "  open a new terminal, so that the shell functions are there"
! with codex || echo "  Codex: cd ${DIRS[0]} && codex, trust all the hooks it lists, then send a first message (hi)"
! with antigravity || echo "  Antigravity: cd ${DIRS[0]} && agy, log in if it asks, then send a first message (hi)"
! with dsh || echo "  dsh: cd ${DIRS[0]} && dsh web"
[ "$COMMITS" -eq 1 ] || echo "  agents here cannot commit on the reviewer's authorization; add --allow-commits for that"
[ "${#NOTES[@]}" -eq 0 ] || printf 'note: %s\n' "${NOTES[@]}"
