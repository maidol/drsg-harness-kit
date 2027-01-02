#!/usr/bin/env bash
# remote-setup.sh from end to end: one command sets a second machine up. `box` and
# `hub` are two home directories and one real memory daemon; ssh, systemctl, sudo and
# loginctl are stand-ins (ssh runs the command in the hub's home), a tunnel is a small
# forwarder. setup.sh, remote.py and tunnel-watch.py are the real ones, except that
# `setup.sh --repo`, which needs plugins from the network, makes a graph that only listens.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
BIN="${DRSG_MEM_BIN:-$HOME/.drsg-memory/bin/drsg}"
[ -x "$BIN" ] || BIN="$(command -v drsg || true)"
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  echo "SKIP remote-setup: no drsg binary (set DRSG_MEM_BIN)"
  exit 0
fi
T="$(cd "$(mktemp -d)" && pwd -P)"
DAEMON=""
trap 'kill $DAEMON $(cat "$T"/run/*.pid 2>/dev/null) 2>/dev/null; wait 2>/dev/null; rm -rf "$T"' EXIT
port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
PORT="$(port)"; TUNNEL="$(port)"
DRSG_TOKEN=fake-token "$BIN" --db "$T/memory.drsg" serve --addr "127.0.0.1:$PORT" >"$T/daemon.log" 2>&1 &
DAEMON=$!
for _ in $(seq 1 50); do curl -sf -m 1 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break; sleep 0.2; done
curl -s -m 5 -H 'Content-Type: application/json' -H 'Authorization: Bearer fake-token' "http://127.0.0.1:$PORT/rpc" \
  -d '{"jsonrpc":"2.0","id":1,"method":"plane.create","params":{"name":"memory"}}' >/dev/null

mkdir -p "$T/bin" "$T/run" "$T/kit" "$T/box/.local/bin" "$T/hub/.drsg-memory/tools" "$T/hub/.claude"
cp -a "$REPO/tools" "$REPO/skills" "$REPO/claude" "$REPO/install-drsg.sh" "$T/kit/"
cp -a "$REPO/setup.sh" "$T/kit/setup-real.sh"
cp "$REPO/remote-setup.sh" "$T/kit/remote-setup.sh"
cp "$REPO"/tools/*.py "$T/hub/.drsg-memory/tools/"
cp -a "$REPO/tools/templates" "$T/hub/.drsg-memory/tools/"
cat >"$T/kit/setup.sh" <<'SH'
#!/usr/bin/env bash
echo "$*" >>"$T/setup-calls"
if [ "$1" != --repo ]; then exec bash "$(dirname "$0")/setup-real.sh" "$@"; fi
[ ! -e "$T/graph-fails" ] || exit 1
python3 - "$2" <<'PY'
import json, os, subprocess, sys
repo, run = sys.argv[1], os.environ["T"] + "/run/"
registry, config = os.path.expanduser("~/.drsg-memory/graphs"), repo + "/.mcp.json"
known = open(registry).read() if os.path.exists(registry) else ""
if repo + "\n" not in known:
    graph = subprocess.Popen([sys.executable, "-u", "-m", "http.server", "--bind", "127.0.0.1", "0", "-d", run],
                             stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    port = graph.stdout.readline().split("port ")[1].split()[0]
    with open(run + "graph%s.pid" % port, "w") as f:
        f.write(str(graph.pid))
    with open(config, "w") as f:
        json.dump({"mcpServers": {"drsg-watch": {"type": "http", "url": "http://127.0.0.1:%s/mcp" % port,
                                                 "headers": {"Authorization": "Bearer graph-token"}}}}, f)
    with open(registry, "a") as f:
        f.write(repo + "\n")
os.makedirs(repo + "/graph.drsg", exist_ok=True)
PY
SH
cat >"$T/bin/ssh" <<'PY'
#!/usr/bin/env python3
import os, subprocess, sys
T, args = os.environ["T"], sys.argv[1:]
assert "BatchMode=yes" in args or args[0] == "--", args      # a question would hang
if os.path.exists(T + "/no-login"):
    sys.exit("Permission denied (publickey).")
if "-W" in args:
    port = args[args.index("-W") + 1].rsplit(":", 1)[1]
    print("HTTP/1.1 200 OK" if os.path.exists(T + "/run/far" + port) else "", flush=True)
    sys.exit()
while args[0].startswith("-"):
    args = args[1 if args[0] == "--" else 2:]
assert args[0] == "hub", args
sys.exit(subprocess.run(["sh", "-c", args[1]], env=dict(os.environ, HOME=T + "/hub")).returncode)
PY
cat >"$T/bin/systemctl" <<'PY'
#!/usr/bin/env python3
import fnmatch, os, re, signal, subprocess, sys
T, args = os.environ["T"], sys.argv[1:]
assert args.pop(0) == "--user"
units, run = os.path.expanduser("~/.config/systemd/user/"), T + "/run/"
verb, rest = args[0], [a for a in args[1:] if a != "--quiet"]
unit = rest[0] if rest else ""
unit += "" if "." in unit or "*" in unit else ".service"
command = lambda: re.search(r"^ExecStart=(.*)$", open(units + unit).read(), re.M).group(1)
active = os.path.exists(run + unit + ".on")
with open(T + "/systemctl-calls", "a") as f:
    f.write(" ".join([verb, unit]) + "\n")
if verb == "show-environment":
    sys.exit(os.path.exists(T + "/no-bus"))
elif verb == "list-unit-files":
    for name in sorted(os.listdir(units)) if os.path.isdir(units) else []:
        if fnmatch.fnmatchcase(name, unit):
            print(name, "enabled", "enabled")
elif verb == "show":
    line = command()
    print("ActiveState=%s\nExecStart={ path=%s ; argv[]=%s ; ignore_errors=no }\nActiveEnterTimestampMonotonic=0"
          % ("active" if active else "inactive", line.split()[0], line))
elif verb == "is-active":
    sys.exit(0 if active else 3)
elif verb in ("start", "restart"):
    line = command()
    near = re.search(r" -L (\d+):", line)
    far = re.search(r" -R 127\.0\.0\.1:(\d+):", line)
    if near and not active and not os.path.exists(T + "/tunnel-fails"):
        tunnel = subprocess.Popen([sys.executable, T + "/tunnel.py", near.group(1), os.environ["HUB_PORT"]],
                                  stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        open(run + unit + ".pid", "w").write(str(tunnel.pid))
    if far:
        open(run + "far" + far.group(1), "w")
    open(run + unit + ".on", "w")
elif verb == "stop" and active:
    os.remove(run + unit + ".on")
    if os.path.exists(run + unit + ".pid"):
        os.kill(int(open(run + unit + ".pid").read()), signal.SIGTERM)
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
cat >"$T/bin/loginctl" <<'SH'
#!/bin/sh
if [ "$1" = show-user ]; then cat "$T/linger"; else echo "loginctl $*" >>"$T/sudo-calls"; echo yes >"$T/linger"; fi
SH
cat >"$T/bin/sudo" <<'SH'
#!/bin/sh
echo "sudo $*" >>"$T/sudo-calls"
case "$1" in apparmor_parser) ;; *) exec "$@" ;; esac
SH
cat >"$T/bin/drsg" <<'SH'
#!/bin/sh
case "$1 $2" in
  "plugin list") echo "NAME  VERSION"; cat "$T/plugins" ;;
  "plugin install") echo "$3" >>"$T/plugin-calls"; [ "$3" != "$(cat "$T/no-plugin" 2>/dev/null)" ] && echo "$3    2" >>"$T/plugins" ;;
  *) echo "drsg 0" ;;
esac
SH
printf '#!/bin/sh\necho "1.6.7"\n' >"$T/box/.local/bin/agy"
chmod +x "$T"/bin/* "$T"/kit/*.sh "$T/box/.local/bin/agy"
echo no >"$T/linger"; echo 1 >"$T/userns"; : >"$T/plugins"
printf 'DRSG_TOKEN=fake-token\n' >"$T/hub/.drsg-memory/env"
for name in bash python3 curl git; do ln -s "$(command -v "$name")" "$T/bin/$name"; done
cat >"$T/hub/.claude/CLAUDE.md" <<'MD'
@AGENT-EFFICIENCY.md

## Git 提交身份

the identity rule

## 跨项目提交授权例外

the exception
```bash
## not a heading
```
its last line

## Private

not for the other machine
MD
for name in app second docs; do
  git init -q "$T/box/$name"
  git -C "$T/box/$name" config user.name Tester
  git -C "$T/box/$name" config user.email tester@example.invalid
done
touch "$T/box/app/main.go" "$T/box/app/tool.py" "$T/box/second/lib.rs" "$T/box/docs/notes.txt"
for name in app second docs; do git -C "$T/box/$name" add .; done

pass=0; fail=0
check() {
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); printf 'FAIL %s\n     got  %s\n     want %s\n' "$1" "$2" "$3"; fi
}
finish() { echo "PASS=$pass FAIL=$fail"; [ "$fail" -eq 0 ]; exit; }
box() {
  env -i HOME="$T/box" USER="${USER:-tester}" PATH="$T/bin:/usr/bin:/bin" T="$T" HUB_PORT="$PORT" DRSG_TUNNEL_PORT="$TUNNEL" \
    DRSG_TUNNEL_SSH="$T/bin/ssh" AGY_USERNS_FILE="$T/userns" AGY_APPARMOR_FILE="$T/apparmor" "$@"
}
run() { box bash "$T/kit/remote-setup.sh" "$@" >"$T/out" 2>"$T/err" </dev/null; CODE=$?; }
snapshot() { (cd "$T/box" && find . -type f -not -path './.git/*' -exec sha256sum {} + | sort -k2); cat "$T/sudo-calls" 2>/dev/null; }
A="$T/box/app"; MEM="$T/box/.drsg-memory"; UNITS="$T/box/.config/systemd/user"
AUTH="$T/hub/.drsg-memory/commit-auth.json"

# 1. What is missing is said at once, and nothing is changed.
before="$(snapshot)"
touch "$T/no-bus"; mkdir "$T/box/plain"; git -C "$T/box/docs" config --unset user.email
run --codex --allow-commits "$T/box/gone" "$T/box/plain" "$T/box/docs"
check "every problem at once" "$CODE $(grep -v '^nothing' "$T/err")" "1 ERROR: systemctl --user does not work here; log in as this user directly or over SSH, not with su
ERROR: --name is needed the first time
ERROR: codex is not installed (--codex)
ERROR: no directory $T/box/gone
ERROR: $T/box/plain is not the top directory of a Git repository
ERROR: $T/box/docs has no Git identity; set user.name and user.email
ERROR: --hub is needed"
rm "$T/no-bus"; rmdir "$T/box/plain"; git -C "$T/box/docs" config user.email tester@example.invalid
printf '#!/bin/sh\necho "codex 0"\n' >"$T/bin/codex"; chmod +x "$T/bin/codex"
run --hub hub --name box --allow-commits "$A"
check "a hub without a reviewer" "$CODE $(cat "$T/err")" "1 ERROR: hub names no reviewer in ~/.drsg-memory/commit-auth.json
nothing was changed"
echo '{"reviewer": "/hub/reviewer"}' >"$AUTH"
sed -i.bak 's/^## Git 提交身份$/## Git/' "$T/hub/.claude/CLAUDE.md"
run --hub hub --name box --allow-commits "$A"
check "a hub without one of the two sections" "$CODE $(cat "$T/err")" "1 ERROR: hub has no section \"Git 提交身份\" in ~/.claude/CLAUDE.md
nothing was changed"
mv "$T/hub/.claude/CLAUDE.md.bak" "$T/hub/.claude/CLAUDE.md"
touch "$T/no-login"; run --hub hub --name box "$A"; rm "$T/no-login"
check "no login" "$CODE $(tail -n2 "$T/err")" "1 ERROR: ssh hub does not work without a password; the first time, log in by hand to confirm the host key
nothing was changed"
mv "$T/hub/.drsg-memory/env" "$T/env.away"; run --hub hub --name box "$A"; mv "$T/env.away" "$T/hub/.drsg-memory/env"
check "no daemon on the hub" "$CODE $(head -n1 "$T/err")" "1 ERROR: hub has no memory daemon; run setup.sh there first"
for name in hub Box 'a b'; do
  run --hub hub --name "$name" "$A"
  check "the name '$name'" "$CODE $(head -n1 "$T/err")" "1 ERROR: --name is lower-case letters, digits, dots, dashes and underscores, and not hub"
done
run --hub=x --name box "$A"; check "an unknown option" "$CODE $(cat "$T/err")" "1 ERROR: unknown option --hub=x; see --help"
run --hub -oProxyCommand=x --name box "$A"; check "a hub that is an ssh option" "$CODE $(head -n1 "$T/err")" "1 ERROR: --hub is an SSH name, as in ssh NAME"
run --hub hub --name box; check "no project" "$CODE $(head -n1 "$T/err")" "1 ERROR: name at least one project directory"
mkdir -p "$MEM/memory.drsg"; run --hub hub --name box "$A"; rmdir "$MEM/memory.drsg" "$MEM"
check "a machine with its own memory" "$CODE $(head -n1 "$T/err")" "1 ERROR: this machine has a memory daemon of its own ($MEM); it is left alone. Move that directory away first"
python3 -m http.server --bind 127.0.0.1 "$TUNNEL" >/dev/null 2>&1 & SQUAT=$!
for _ in $(seq 1 50); do curl -s -m 1 "http://127.0.0.1:$TUNNEL/" >/dev/null && break; sleep 0.1; done
run --hub hub --name box "$A"; kill "$SQUAT"; wait "$SQUAT" 2>/dev/null
check "the port is taken" "$CODE $(head -n1 "$T/err")" "1 ERROR: something else already listens on port $TUNNEL here, perhaps a tunnel opened by hand; stop it first"
mkdir -p "$UNITS"; printf '[Service]\nExecStart=/usr/bin/ssh -N other\n' >"$UNITS/drsg-tunnel.service"
run --hub hub --name box "$A"
check "another tunnel of that name" "$CODE $(head -n1 "$T/err")" "1 ERROR: $UNITS/drsg-tunnel.service is another tunnel than the one this would write; it is left alone"
rm -r "$T/box/.config"
check "nothing was changed" "$(snapshot)" "$before"

# 2. A step that fails: the same command again goes on from there.
ARGS=(--hub hub --name box --codex --antigravity --allow-commits "$A")
touch "$T/graph-fails"; run "${ARGS[@]}"; rm "$T/graph-fails"
check "a failed step stops it" "$CODE" "1"
run "${ARGS[@]}"
check "the same command finishes" "$CODE $(grep -v '^note: ' "$T/err" | grep -c ERROR)" "0 0"
[ "$CODE" -eq 0 ] || { tail -n 20 "$T/out" "$T/err"; finish; }
check "joined under its name" "$(grep -c '^DRSG_HOST=box$' "$MEM/env")" "1"
check "the token is shown nowhere" "$(cat "$T/out" "$T/err" | grep -cE 'fake-token|graph-token')" "0"
check "the agents that were named" "$(grep '^agents set up' "$T/out")" "agents set up for $A: Claude Code, Codex, Antigravity"
check "documents stay in the project" "$(grep -c -- "^--no-superpowers-docs $A$" "$T/setup-calls")" "2"
check "sudo, once each" "$(sed "s/$(id -un)/ME/" "$T/sudo-calls")" "sudo loginctl enable-linger ME
loginctl enable-linger ME
sudo tee $T/apparmor
sudo apparmor_parser -r $T/apparmor"
check "the profile names agy" "$(grep '^profile' "$T/apparmor")" "profile agy $T/box/.local/bin/agy flags=(unconfined) {"
check "the reviewer of the hub" "$(cat "$MEM/commit-auth.json")" '{"reviewer": "/hub/reviewer"}'
WANT="$(sed -n '/^## Git/,/^its last/p' "$T/hub/.claude/CLAUDE.md")"
for file in .claude/CLAUDE.md .codex/AGENTS.md .gemini/AGENTS.md; do
  check "the two sections, whole and last, in $file" "$(tail -n "$(wc -l <<<"$WANT")" "$T/box/$file")" "$WANT"
  check "once in $file, and nothing else of yours" "$(grep -cE '^## (Git 提交身份|跨项目提交授权例外|Private)$' "$T/box/$file")" "2"
done
check "the plugins its files need" "$(sort -u "$T/plugin-calls" | tr '\n' ' ')" "go py "
GRAPHS=("$UNITS"/drsg-graph-tunnel-*.service)
check "one tunnel for the graph" "${#GRAPHS[@]} $(grep -c ' -R 127.0.0.1:' "${GRAPHS[0]}")" "1 1"
check "every tunnel carries" "$(sed -n '/^== tunnels/,/^== shared/p' "$T/out" | grep -c ': works$')" "2"
check "they are watched from the installed copy" "$(grep -c "$MEM/tools/tunnel-watch.py" "$UNITS/drsg-keep-tunnels.service")" "1"
check "the hub knows the graph" "$(cat "$T"/hub/.drsg-memory/remote-graphs/*/.mcp.json | jq -r .graph.address)" "box:$A"
check "what is left to do by hand" "$(sed -n '/^once, /,$p' "$T/out" | grep -v '^note: something')" "once, if you have not done it yet:
  open a new terminal, so that the shell functions are there
  Codex: cd $A && codex, trust all the hooks it lists, then send a first message (hi)
  Antigravity: cd $A && agy, log in if it asks, then send a first message (hi)"

# 3. Again: nothing is added twice, nothing is restarted, no sudo.
files() { sha256sum "$T"/box/.claude/CLAUDE.md "$T"/box/.codex/AGENTS.md "$T"/box/.gemini/AGENTS.md "$UNITS"/*.service "$MEM/commit-auth.json" "$MEM/env" "$T/sudo-calls" "$T/plugin-calls"; }
before="$(files)"; : >"$T/systemctl-calls"
run --hub hub --codex --antigravity --allow-commits "$A"
check "again, without the name" "$CODE" "0"
check "the same files" "$(files)" "$before"
check "the tunnels keep running" "$(grep -cE '^(re)?start drsg-(graph-)?tunnel|^stop' "$T/systemctl-calls")" "0"
run --hub hub --name other "$A"
check "another name" "$CODE $(head -n1 "$T/err")" "1 ERROR: this machine already joined as box; its name cannot be changed to other"
run --hub elsewhere "$A"
check "another hub" "$(grep -c 'is another tunnel than' "$T/err")" "1"
echo '{"reviewer": "/hub/other"}' >"$AUTH"; run --hub hub --allow-commits "$A"; echo '{"reviewer": "/hub/reviewer"}' >"$AUTH"
check "another reviewer" "$CODE $(head -n1 "$T/err")" "1 ERROR: $MEM/commit-auth.json names another reviewer than hub does; it is left alone"

# 4. More projects, in a second run, with what they need and without the rest.
echo sql >"$T/no-plugin"; touch "$T/box/second/a.sql"; git -C "$T/box/second" add .
run --hub hub --diff-only "$T/box/second" "$T/box/docs"
check "two more projects" "$CODE" "0"
check "only Claude Code there" "$(grep '^agents set up' "$T/out")" "agents set up for $T/box/second: Claude Code
agents set up for $T/box/docs: Claude Code"
check "only diffs leave them" "$(for d in second docs app; do git -C "$T/box/$d" config drsg.candidate || echo unset; done | tr '\n' ' ')" "diff diff unset "
check "a graph of its own" "$(ls "$UNITS" | grep -c '^drsg-graph-tunnel-')" "2"
check "what it did without" "$(grep '^note: .*graph' "$T/out")" "note: $T/box/second: the code graph plugin sql could not be installed; its files are not in the graph
note: $T/box/docs: no code graph, no plugin reads its files"
check "commits stay off and it says so" "$(grep -c 'add --allow-commits' "$T/out")" "1"
: >"$T/setup-calls"; run --hub hub --no-graph "$T/box/second"
check "--no-graph" "$CODE $(grep -c -- '^--repo' "$T/setup-calls")" "0 0"
rm "$T/no-plugin"

# 5. The port of a graph daemon changed: its tunnel, here one that was written by hand
# under a name of its own, is rewritten and not doubled.
mv "${GRAPHS[0]}" "$UNITS/drsg-graph-tunnel.service"; GRAPHS=("$UNITS/drsg-graph-tunnel.service")
sed -i 's/^\(ExecStart=.* -R 127\.0\.0\.1:[0-9]*:127\.0\.0\.1:\)[0-9]*/\11/' "${GRAPHS[0]}"
run --hub hub "$A"
check "the graph's tunnel follows its daemon" "$CODE $(ls "$UNITS" | grep -c '^drsg-graph-tunnel') $(grep -c ':127.0.0.1:1 ' "${GRAPHS[0]}")" "0 2 0"

# 6. --check
before="$(snapshot)"; run --check
check "--check changes nothing" "$(snapshot)" "$before"
check "--check shows the state" "$(grep -cE '^== |: works$|^machine box, |^  box:|^Audit Result' "$T/out")" "11"
rm "$T/run/drsg-tunnel.service.on"; run --check
check "--check fails when a tunnel is down" "$CODE" "1"
finish
