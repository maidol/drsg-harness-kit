#!/usr/bin/env bash
# A machine without a daemon joins another one's: remote.py, then setup.sh. The
# second machine is a home directory of its own with no drsg on PATH; the SSH
# tunnel is a small forwarder that can be cut.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
BIN="${DRSG_MEM_BIN:-$HOME/.drsg-memory/bin/drsg}"
[ -x "$BIN" ] || BIN="$(command -v drsg || true)"
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  echo "SKIP remote-join: no drsg binary (set DRSG_MEM_BIN)"
  exit 0
fi
T="$(cd "$(mktemp -d)" && pwd -P)"
PIDS=""
trap 'for p in $PIDS; do kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; done; rm -rf "$T"' EXIT
port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
up() { for _ in $(seq 1 50); do curl -sf -m 1 "http://127.0.0.1:$1/health" >/dev/null 2>&1 && return; sleep 0.2; done; }
PORT="$(port)"; TUNNEL="$(port)"
DRSG_TOKEN=fake-token "$BIN" --db "$T/memory.drsg" serve --addr "127.0.0.1:$PORT" >"$T/daemon.log" 2>&1 &
PIDS="$!"
up "$PORT"
cat > "$T/tunnel.py" <<'PY'
import socket, sys, threading
def pump(a, b):
    try:
        while (data := a.recv(65536)):
            b.sendall(data)
        b.shutdown(socket.SHUT_WR)
    except OSError:
        pass
server = socket.create_server(("127.0.0.1", int(sys.argv[1])))
while True:
    near, _ = server.accept()
    far = socket.create_connection(("127.0.0.1", int(sys.argv[2])))
    for pair in ((near, far), (far, near)):
        threading.Thread(target=pump, args=pair, daemon=True).start()
PY
python3 "$T/tunnel.py" "$TUNNEL" "$PORT" & CUT=$!
PIDS="$PIDS $CUT"
up "$TUNNEL"

pass=0; fail=0
check() {
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); printf 'FAIL %s\n     got  %s\n     want %s\n' "$1" "$2" "$3"; fi
}
# Only system commands: neither drsg nor claude is on this machine.
mkdir -p "$T/bin" "$T/box/work/app"
for name in bash python3 curl git; do ln -s "$(command -v "$name")" "$T/bin/$name"; done
box() { env -i HOME="$T/box" PATH="$T/bin:/usr/bin:/bin" "$@"; }
if box sh -c 'command -v drsg || command -v claude' >/dev/null; then
  echo "SKIP remote-join: drsg or claude is in /usr/bin"
  exit 0
fi
query() {
  curl -s -m 5 -H 'Content-Type: application/json' -H 'Authorization: Bearer fake-token' "http://127.0.0.1:$PORT/rpc" \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$1\",\"params\":$2}"
}
paths() { query plane.cypher '{"plane":"memory","query":"MATCH (p:Project) RETURN key(p), p.path","params":{}}' | jq -c '[.result.rows[]]|sort'; }
join() { box python3 "$REPO/tools/remote.py" join "$@" 2>&1; }
check "a daemon that was never set up" "$(echo fake-token | join box --addr "127.0.0.1:$TUNNEL" | sed 's/:[0-9]*\/rpc//; s/ (.*//')" \
  "ERROR: the daemon at http://127.0.0.1 has no memory plane yet; run setup.sh on its machine first"
query plane.create '{"name":"memory"}' >/dev/null
query node.create '{"plane":"memory","key":"app","labels":["Project"],"properties":{"path":"/hub/app"}}' >/dev/null
ENV="$T/box/.drsg-memory/env"

# 1. What join refuses. Nothing is written.
check "a wrong token" "$(echo wrong | join box --addr "127.0.0.1:$TUNNEL" | sed 's/:[0-9]*\/rpc//')" \
  "ERROR: the daemon at http://127.0.0.1 refused the token"
check "the name of the daemon's own machine" "$(echo fake-token | join hub)" \
  "ERROR: NAME is lower-case letters, digits, dots, dashes and underscores, and not hub"
check "an address outside this machine" "$(echo fake-token | join box --addr hub.example:7700)" \
  "ERROR: hub.example:7700 is not a loopback address: the token and every Event would cross the network unencrypted. Use an SSH tunnel, or --plain-http inside a VPN."
mkdir -p "$T/box/.drsg-memory/memory.drsg"
check "a machine with its own memory" "$(echo fake-token | join box --addr "127.0.0.1:$TUNNEL")" \
  "ERROR: this machine has a memory daemon of its own ($T/box/.drsg-memory). Move that directory away first; its projects have to be set up again after joining."
rmdir "$T/box/.drsg-memory/memory.drsg"
check "nothing was written" "$(ls -A "$T/box/.drsg-memory")" ""

# 2. Join, then set a project up without a drsg binary.
check "joined" "$(echo fake-token | join box --addr "127.0.0.1:$TUNNEL")" \
  "joined 127.0.0.1:$TUNNEL as box (token saved in $ENV, not shown)
next: ./setup.sh --project DIR [--codex] [--dsh] [--antigravity]"
check "only the user can read the token" "$(stat -c %a "$ENV")" "600"
box bash "$REPO/setup.sh" --project "$T/box/work/app" >"$T/setup.log" 2>&1
check "setup succeeds" "$?" "0"
check "it says why there is no binary" "$(grep -c '^   not needed: this machine uses the memory daemon of another one$' "$T/setup.log")" "1"
check "the token is not printed" "$(grep -c fake-token "$T/setup.log")" "0"
check "the project has its machine's name" "$(paths)" "[[\"app\",\"/hub/app\"],[\"app@box\",\"box:$T/box/work/app\"]]"
check "and its hooks know it" "$(grep '^DRSG_HOST=\|^DRSG_API=' "$T/box/work/app/.drsg/env")" \
  "DRSG_API=http://127.0.0.1:$TUNNEL/rpc
DRSG_HOST=box"
check "status" "$(box python3 "$REPO/tools/remote.py" status)" "machine box, daemon http://127.0.0.1:$TUNNEL/rpc: ok
  box:$T/box/work/app"
check "serve.sh status asks the same" "$(box bash "$T/box/.drsg-memory/tools/serve.sh" status | head -1)" \
  "machine box, daemon http://127.0.0.1:$TUNNEL/rpc: ok"
box bash "$REPO/setup.sh" --all-projects >"$T/all.log" 2>&1
check "--all-projects takes this machine's only" "$(grep -E '^(ok|FAILED|skipped|summary)' "$T/all.log")" \
  "ok $T/box/work/app
summary: 1 ok, 0 failed, 0 skipped"
mkdir "$T/agy"; ln -s /bin/true "$T/agy/agy"   # setup.sh only looks whether it is there
box env PATH="$T/agy:$T/bin:/usr/bin:/bin" bash "$REPO/setup.sh" --project "$T/box/work/app" --antigravity >"$T/agy.log" 2>&1
check "Antigravity can be turned on here" "$? $(jq -c .projects "$T/box/.drsg-memory/antigravity.json")" "0 [\"$T/box/work/app\"]"

started() {
  echo '{"session_id":"s","source":"startup"}' |
    box env CLAUDE_PROJECT_DIR="$T/box/work/app" python3 "$T/box/work/app/.claude/hooks/session_start.py" | jq -r .systemMessage
}
check "the session start does not miss backups here" "$(started | grep -ci backup)" "0"

# 3. Names.
check "another name for the same machine" "$(echo fake-token | join other --addr "127.0.0.1:$TUNNEL")" \
  "ERROR: this machine already joined as box; its projects are stored under that name"
check "the same name again is fine" "$(echo fake-token | join box --addr "127.0.0.1:$TUNNEL" | head -1)" \
  "joined 127.0.0.1:$TUNNEL as box (token saved in $ENV, not shown)"
mv "$T/box/.drsg-memory" "$T/box/first"
check "a second machine cannot take the name" "$(echo fake-token | join box --addr "127.0.0.1:$TUNNEL")" \
  "ERROR: box is already the name of a machine with 1 project(s) here. Take another name, or pass --again when this is that machine."
check "unless it is that machine" "$(echo fake-token | join box --again --addr "127.0.0.1:$TUNNEL" | wc -l)" "2"
rm -rf "$T/box/.drsg-memory"; mv "$T/box/first" "$T/box/.drsg-memory"

# 4. The tunnel is cut: nothing here may start a daemon with an empty memory.
kill "$CUT"; wait "$CUT" 2>/dev/null
check "serve.sh does not start one" "$(box bash "$T/box/.drsg-memory/tools/serve.sh" start 2>&1; echo "$?")" \
  "ERROR: the memory daemon runs on another machine; restore the SSH tunnel instead
1"
box bash "$REPO/setup.sh" --project "$T/box/work/app" >"$T/cut.log" 2>&1
check "setup fails" "$?" "1"
check "and names the tunnel" "$(tail -1 "$T/cut.log")" \
  "ERROR: no answer from 127.0.0.1:$TUNNEL; the memory daemon runs on another machine: is the SSH tunnel up?"
check "no database appeared" "$(ls "$T/box/.drsg-memory" | grep -c drsg)" "0"
check "the session start says so" "$(started)" \
  "⚠ DrSG memory daemon on the other machine is unreachable. This session has no briefing, Events, or recall. Restore the SSH tunnel, then restart the session."
[ "$fail" -eq 0 ] && echo "PASS $pass" || { echo "FAILED $fail of $((pass + fail))"; tail -5 "$T/setup.log"; exit 1; }
