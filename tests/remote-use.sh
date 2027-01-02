#!/usr/bin/env bash
# remote.py use: a machine that joined another one's memory works for a reviewer of its
# own for a while, and goes back. `box` is a home directory; both memories are real
# daemons. systemctl is a stand-in, a tunnel is a small forwarder.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
BIN="${DRSG_MEM_BIN:-$HOME/.drsg-memory/bin/drsg}"
[ -x "$BIN" ] || BIN="$(command -v drsg || true)"
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  echo "SKIP remote-use: no drsg binary (set DRSG_MEM_BIN)"
  exit 0
fi
BIN="$(readlink -f "$BIN")"
T="$(cd "$(mktemp -d)" && pwd -P)"
HUB=""; AGENT=""
box() { env -i HOME="$T/box" PATH="$T/bin:/usr/bin:/bin" T="$T" HUB_PORT="$PORT" REAL_DRSG="$BIN" "$@"; }
trap 'box bash "$T/box/.drsg-memory/tools/serve.sh" stop >/dev/null 2>&1; kill $HUB $AGENT $(cat "$T"/run/*.pid 2>/dev/null) 2>/dev/null; wait 2>/dev/null; rm -rf "$T"' EXIT
port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
PORT="$(port)"; TUNNEL="$(port)"
DRSG_TOKEN=fake-token "$BIN" --db "$T/hub.drsg" serve --addr "127.0.0.1:$PORT" >"$T/hub.log" 2>&1 &
HUB=$!
up() { for _ in $(seq 1 50); do curl -sf -m 1 "http://127.0.0.1:$1/health" >/dev/null 2>&1 && return; sleep 0.2; done; }
up "$PORT"
# rpc PORT METHOD PARAMS: PORT is the hub's own, or the one the whole box uses.
rpc() {
  curl -s -m 5 -H 'Content-Type: application/json' -H 'Authorization: Bearer fake-token' "http://127.0.0.1:$1/rpc" \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$2\",\"params\":$3}"
}
ask() { rpc "$1" plane.cypher "{\"plane\":\"memory\",\"query\":\"$2\",\"params\":{}}" | jq -c '[.result.rows[][0]]|sort'; }
rpc "$PORT" plane.create '{"name":"memory"}' >/dev/null
rpc "$PORT" node.create '{"plane":"memory","key":"reviewer","labels":["Project"],"properties":{"path":"/hub/reviewer"}}' >/dev/null

mkdir -p "$T/bin" "$T/run" "$T/box/app" "$T/box/rev" "$T/box/bare" "$T/box/.config/systemd/user"
for name in bash python3 curl git; do ln -s "$(command -v "$name")" "$T/bin/$name"; done
for name in codex agy; do ln -s /bin/true "$T/bin/$name"; done
cat >"$T/drsg" <<'SH'
#!/bin/sh
[ ! -e "$T/daemon-fails" ] || { echo "no daemon today" >&2; exit 1; }
exec "$REAL_DRSG" "$@"
SH
cat >"$T/bin/systemctl" <<'PY'
#!/usr/bin/env python3
import fnmatch, os, re, signal, subprocess, sys
T, (user, verb, unit, *_) = os.environ["T"], sys.argv[1:]
assert user == "--user"
units, run = os.path.expanduser("~/.config/systemd/user/"), T + "/run/"
on, enabled = run + unit + ".on", run + unit + ".enabled"
if verb == "list-unit-files":
    for name in sorted(os.listdir(units)):
        if fnmatch.fnmatchcase(name, unit):
            print(name, "enabled" if os.path.exists(run + name + ".enabled") else "disabled", "enabled")
    sys.exit()
line = re.search(r"^ExecStart=(.*)$", open(units + unit).read(), re.M).group(1)
if verb == "show":
    print("ActiveState=%s\nExecStart={ path=%s ; argv[]=%s ; ignore_errors=no }\nActiveEnterTimestampMonotonic=0"
          % ("active" if os.path.exists(on) else "inactive", line.split()[0], line))
elif verb == "enable":
    open(enabled, "w")
elif verb == "disable":
    if os.path.exists(enabled):
        os.remove(enabled)
elif verb == "start" and not os.path.exists(on):
    open(on, "w")
    near = re.search(r" -L (\d+):", line)
    if near and not os.path.exists(T + "/tunnel-fails"):
        tunnel = subprocess.Popen([sys.executable, T + "/tunnel.py", near.group(1), os.environ["HUB_PORT"]],
                                  stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        open(run + unit + ".pid", "w").write(str(tunnel.pid))
elif verb == "stop" and os.path.exists(on):
    os.remove(on)
    if os.path.exists(run + unit + ".pid"):
        os.kill(int(open(run + unit + ".pid").read()), signal.SIGTERM)
        os.remove(run + unit + ".pid")
    if os.path.exists(T + "/power-cut"):
        os.remove(T + "/power-cut")
        os.kill(os.getppid(), signal.SIGKILL)
PY
cat >"$T/tunnel.py" <<'PY'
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
chmod +x "$T/drsg" "$T/bin/systemctl"
UNITS="$T/box/.config/systemd/user"
unit() { printf '[Service]\nExecStart=%s\n' "$2" >"$UNITS/$1.service"; }
unit drsg-tunnel "/usr/bin/ssh -N -L $TUNNEL:127.0.0.1:7700 hub"
unit drsg-graph-tunnel-24817 "/usr/bin/ssh -N -R 127.0.0.1:24817:127.0.0.1:32849 hub"
unit drsg-old-tunnel "/usr/bin/ssh -N -R 127.0.0.1:24818:127.0.0.1:32850 hub"      # stopped by hand
unit drsg-keep-tunnels "/usr/bin/env python3 tunnel-watch.py run"
for name in drsg-tunnel drsg-graph-tunnel-24817 drsg-keep-tunnels; do
  box systemctl --user enable $name.service; box systemctl --user start $name.service
done
up "$TUNNEL"

pass=0; fail=0
check() {
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); printf 'FAIL %s\n     got  %s\n     want %s\n' "$1" "$2" "$3"; fi
}
MEM="$T/box/.drsg-memory"; APP="$T/box/app"; REV="$T/box/rev"
remote() { box python3 "$MEM/tools/remote.py" "$@" </dev/null 2>&1; echo "= $?"; }
tunnels() { (cd "$T/run" && ls | grep -E '\.(on|enabled)$' | tr '\n' ' '); }
ALL_ON="drsg-graph-tunnel-24817.service.enabled drsg-graph-tunnel-24817.service.on drsg-keep-tunnels.service.enabled drsg-keep-tunnels.service.on drsg-tunnel.service.enabled drsg-tunnel.service.on "
# What the projects and the agents are configured with.
config() { (cd "$T/box" && sha256sum .codex/config.toml .gemini/config/mcp_config.json .claude/settings.json app/.drsg/env); }
side() { cat "$MEM/commit-auth.json"; tunnels; grep -c '^DRSG_LOCAL=1$' "$MEM/env"; ask "$TUNNEL" 'MATCH (p:Project) RETURN p.path'; }
started() {     # DIR SESSION: a new session there; prints what its user is told
  echo "{\"session_id\":\"$2\",\"source\":\"startup\"}" |
    box env CLAUDE_PROJECT_DIR="$1" python3 "$1/.claude/hooks/session_start.py" | jq -r '.systemMessage // ""'
}
recorded() { ask "$1" 'MATCH (s:Session)-[:BELONGS_TO]->(p:Project) RETURN key(s)'; }
post() { box bash -c 'cd "$1" && python3 "$2" post "$3" "$4"' - "$1" "$MEM/tools/event.py" "$2" "$3" >"$T/post.log" 2>&1; echo $?; }
open_for() { box bash -c 'cd "$1" && python3 "$2" list' - "$1" "$MEM/tools/event.py" 2>&1 | grep -cF "$2"; }

echo fake-token | box python3 "$REPO/tools/remote.py" join box --addr "127.0.0.1:$TUNNEL" >/dev/null
box bash "$REPO/setup.sh" --project "$APP" --codex --antigravity >"$T/setup.log" 2>&1 || tail -n5 "$T/setup.log"
echo '{"reviewer": "/hub/reviewer"}' >"$MEM/commit-auth.json"
started "$APP" hub-1 >/dev/null
rpc "$PORT" node.create '{"plane":"memory","key":"ev1","labels":["Event"],"properties":{"status":"open","summary":"from the default reviewer","created_at":1,"kind":"handoff","from_project":"/hub/reviewer"}}' >/dev/null
rpc "$PORT" edge.create '{"plane":"memory","src":"ev1","dst":"app@box","type":"NOTIFY"}' >/dev/null
CONFIG="$(config)"; HUB_SIDE="$(side)"

# 1. What is refused. Nothing is changed.
check "no reviewer the first time" "$(remote use local)" \
  "ERROR: --reviewer DIR is needed the first time: the project here whose sessions review
= 1"
check "a reviewer that is not there" "$(remote use local --reviewer "$T/box/gone")" "ERROR: no directory $T/box/gone
= 1"
check "on the other side already" "$(remote use hub)" "nothing to do: this machine is on that side already (reviewer /hub/reviewer)
= 0"
check "the other machine's reviewer is not set here" "$(remote use hub --reviewer "$REV")" \
  "ERROR: --reviewer goes with use local; the other machine's reviewer is not changed from here
= 1"
check "no binary for a daemon" "$(remote use local --reviewer "$REV")" \
  "ERROR: no drsg binary for a daemon here; run ./install-drsg.sh in the kit first
= 1"
ln -s "$T/drsg" "$T/bin/drsg"
(cd "$APP" && exec env -i HOME="$T/box" bash -c 'exec -a /opt/bin/codex sleep 300') & AGENT=$!
for _ in $(seq 1 50); do grep -q sleep "/proc/$AGENT/comm" && break; sleep 0.1; done
check "an open session" "$(remote use local --reviewer "$REV" --yes)" "ERROR: close these first, they use the memory that would go away:
  codex, pid $AGENT, in $APP
= 1"
kill "$AGENT"; wait "$AGENT" 2>/dev/null; AGENT=""
check "Events that stay behind" "$(remote use local --reviewer "$REV")" \
  "1 open Event(s) stay behind, and are seen again only after switching back:
  box:$APP: from the default reviewer
ERROR: nothing was changed; pass --yes to switch all the same
= 1"
check "the question, answered no" "$(echo n | box script -qec "python3 $MEM/tools/remote.py use local --reviewer $REV" /dev/null | tail -n1 | tr -d '\r')" \
  "switch all the same? [y/N] ERROR: nothing was changed"
mv "$UNITS/drsg-tunnel.service" "$T/unit"
check "a tunnel that could not be opened again" "$(remote use local --reviewer "$REV" --yes)" \
  "ERROR: the tunnel to the other machine is no service drsg-*tunnel*.service here, so it could not be opened again; make it one first (README, \"Reviewer and executor on two machines\")
= 1"
mv "$T/unit" "$UNITS/drsg-tunnel.service"
check "a machine that did not join one" "$(DRSG_MEM_DIR="$T/none" python3 "$REPO/tools/remote.py" use local --reviewer "$REV" 2>&1)" \
  "ERROR: this machine did not join another one's daemon: its reviewer and its memory are its own already"
check "nothing was changed" "$(side)" "$HUB_SIDE"
check "nothing was left" "$(ls -A "$MEM" | grep -cE 'switch|memory\.drsg|^\.new')" "0"

# 2. Its own daemon does not start: everything is as before.
touch "$T/daemon-fails"; OUT="$(remote use local --reviewer "$REV" --yes)"; rm "$T/daemon-fails"
check "a daemon that does not start" "$(tail -n2 <<<"$OUT")" "nothing was switched: this machine is as it was before
= 1"
check "it says why" "$(grep -c 'no daemon today' <<<"$OUT")" "1"
up "$TUNNEL"; check "the default reviewer is back" "$(side)" "$HUB_SIDE"
# Cut off in the middle, with no chance to go back.
touch "$T/power-cut"; remote use local --reviewer "$REV" --yes >/dev/null 2>&1
check "a switch that was cut off is noticed" "$(remote status)" \
  "ERROR: a switch was interrupted; run remote.py use hub, or remote.py use local
= 1"
check "and can be taken back" "$(remote use hub)" "this machine now works for /hub/reviewer
new sessions use the memory of the other machine
= 0"
check "to where it was" "$(side)" "$HUB_SIDE"

# 3. Over to the machine's own reviewer.
check "switched" "$(remote use local --reviewer "$REV" --yes)" "this machine now works for box:$REV
new sessions use the memory of this machine
next: ./setup.sh --project $REV
= 0"
check "reviewer, tunnels and memory together" "$(side)" "{\"reviewer\": \"box:$REV\"}
1
[\"box:$APP\",\"box:$REV\"]"
check "status" "$(remote status)" "machine box, its own daemon http://127.0.0.1:$TUNNEL/rpc: ok
reviewer box:$REV; the other machine's is back with remote.py use hub
  box:$APP
  box:$REV
= 0"
check "no project and no agent was touched" "$(config)" "$CONFIG"
box bash "$REPO/setup.sh" --project "$REV" >"$T/setup2.log" 2>&1
check "the reviewer is set up like any project" "$? $(grep '^DRSG_HOST' "$REV/.drsg/env")" "0 DRSG_HOST=box"
check "the reviewer can send an Event" "$(post "$REV" "$APP" 'from the own reviewer')" "0"
check "the project gets it, and not the other one's" "$(open_for "$APP" 'from the own') $(open_for "$APP" 'from the default')" "1 0"
check "it is the configured reviewer" "$(cd "$REV" && box env DRSG_HOST=box python3 -c "
import sys; sys.path.insert(0, '$MEM/tools'); import mcp_events as m; print(m._configured_reviewer() == m.ev.address('$REV'))")" "True"
check "a session is recorded here, and misses a backup" "$(started "$APP" own-1 | grep -ci backup) $(recorded "$TUNNEL")" '1 ["own-1"]'
check "and not there" "$(recorded "$PORT")" '["hub-1"]'
check "the same again" "$(remote use local)" "nothing to do: this machine is on that side already (reviewer box:$REV)
= 0"
check "join is refused" "$(echo fake-token | box python3 "$MEM/tools/remote.py" join box 2>&1)" \
  "ERROR: this machine uses a memory of its own now; run remote.py use hub first"
check "so is remote-setup.sh" "$(box bash "$REPO/remote-setup.sh" --hub hub "$APP" 2>&1 | grep -c 'works for a reviewer of its own now')" "1"
check "its --check does not miss the tunnels" "$(box bash "$REPO/remote-setup.sh" --check 2>&1 | grep -E '^== tunnels|^machine box')" \
  "machine box, its own daemon http://127.0.0.1:$TUNNEL/rpc: ok"

# 4. Its daemon is not running, as after a restart of the machine.
box bash "$MEM/tools/serve.sh" stop >/dev/null
check "the session says how to start it" "$(started "$APP" own-2)" \
  "⚠ DrSG memory daemon is unreachable. This session has no briefing, Events, or recall. Restore it with: ~/.drsg-memory/tools/serve.sh start"
check "status fails" "$(remote status | tail -n1)" "= 1"
box systemctl --user start drsg-tunnel.service; up "$TUNNEL"
check "a tunnel in its place is noticed" "$(remote status)" \
  "ERROR: what answers at http://127.0.0.1:$TUNNEL/rpc is not this machine's own daemon; run remote.py use hub, then use local
= 1"
box systemctl --user stop drsg-tunnel.service
box bash "$REPO/setup.sh" --project "$APP" >"$T/setup3.log" 2>&1
check "setup.sh starts it" "$? $(box bash "$MEM/tools/serve.sh" status | grep -c '^running')" "0 1"

# 5. Another own reviewer, then back. First the tunnel does not come up.
check "another reviewer of its own" "$(remote use local --reviewer "$T/box/bare" | head -n1) $(jq -r .reviewer "$MEM/commit-auth.json")" \
  "this machine now works for box:$T/box/bare box:$T/box/bare"
remote use local --reviewer "$REV" >/dev/null
OWN_SIDE="$(side)"
touch "$T/tunnel-fails"; OUT="$(remote use hub --yes)"; rm "$T/tunnel-fails"
check "no way to the other machine" "$OUT" \
  "ERROR: no answer from http://127.0.0.1:$TUNNEL/rpc (URLError): is the SSH tunnel up?
nothing was switched: this machine is as it was before
= 1"
check "the own reviewer stays" "$(side)" "$OWN_SIDE"
check "Events stay behind here too" "$(remote use hub | tail -n2)" "ERROR: nothing was changed; pass --yes to switch all the same
= 1"
check "back" "$(remote use hub --yes)" "this machine now works for /hub/reviewer
new sessions use the memory of the other machine
= 0"
check "everything as at first" "$(side)" "$HUB_SIDE"
check "its own daemon is stopped" "$(pgrep -fc -- "--db $MEM/memory.drsg")" "0"
check "the Event is there again" "$(open_for "$APP" 'from the default') $(open_for "$APP" 'from the own')" "1 0"
check "status is the other machine's" "$(remote status | head -n1)" "machine box, daemon http://127.0.0.1:$TUNNEL/rpc: ok"
check "serve.sh starts nothing again" "$(box bash "$MEM/tools/serve.sh" start 2>&1)" \
  "ERROR: the memory daemon runs on another machine; restore the SSH tunnel instead"

# 6. Once more, without the tunnel, and without naming the reviewer.
box systemctl --user stop drsg-tunnel.service
check "what cannot be seen is said" "$(remote use local | head -n1)" \
  "whether Events for this machine are open there cannot be seen: no answer from http://127.0.0.1:$TUNNEL/rpc (URLError): is the SSH tunnel up?"
check "the reviewer is remembered" "$(remote use local --yes | head -n1)" "this machine now works for box:$REV"
check "and so is what its memory held" "$(recorded "$TUNNEL") $(open_for "$APP" 'from the own')" '["own-1"] 1'
remote use hub --yes >/dev/null
check "the tunnels are all back" "$(tunnels)" "$ALL_ON"
# Without --allow-commits no reviewer is configured on the other side.
rm "$MEM/commit-auth.json"; remote use local --yes >/dev/null; remote use hub --yes >/dev/null
check "none before, none after" "$(ls "$MEM" | grep -c '^commit-auth')" "0"
check "the token is in no output" "$(cat "$T"/setup*.log | grep -c fake-token)" "0"
check "only the user can read the files" "$(stat -c %a "$MEM/env" "$MEM/reviewer-switch.json" | sort -u)" "600"
echo "PASS=$pass FAIL=$fail"; [ "$fail" -eq 0 ]
