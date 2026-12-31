#!/usr/bin/env bash
# tunnel-watch.py restarts a tunnel that carries nothing, and only that. `systemctl`
# and `ssh` are stand-ins that read what to do from files; this end of a tunnel is a
# real port. The clock is moved by hand, so nothing here waits for a minute.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
T="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/units" "$T/there" "$T/home"
cat >"$T/bin/systemctl" <<'PY'
#!/usr/bin/env python3
import fnmatch, os, sys
T, args = os.environ["T"], sys.argv[1:]
if os.path.exists(T + "/no-bus"):
    sys.exit("Failed to connect to bus: Operation not permitted")
assert args.pop(0) == "--user", "not the user's systemd"
units = T + "/units/"
if args[0] == "list-unit-files":
    for name in os.listdir(units):
        if fnmatch.fnmatchcase(name, args[1]):
            print(name, "enabled", "enabled")
elif args[0] == "show":
    state, started, command = open(units + args[1]).read().split("\n")[:3]
    print("ActiveState=" + state)
    print("ExecStart={ path=%s ; argv[]=%s ; ignore_errors=no ; pid=1 }" % (command.split()[0], command))
    print("ActiveEnterTimestampMonotonic=" + started)
else:
    with open(T + "/calls", "a") as f:
        f.write(" ".join(args) + "\n")
PY
cat >"$T/bin/ssh" <<'PY'
#!/usr/bin/env python3
import json, os, sys, time
T, args = os.environ["T"], sys.argv[1:]
with open(T + "/ssh-args", "w") as f:
    json.dump(args, f)
port = args[args.index("-W") + 1].rsplit(":", 1)[1]
what = open(T + "/there/" + port).read()
if what == "answers":
    assert sys.stdin.readline().startswith("GET ")
    print("HTTP/1.1 405 Method Not Allowed", flush=True)
    time.sleep(30)
elif what == "silent":
    time.sleep(30)
elif what == "hangs up":
    sys.exit(0)
elif what == "refused":
    sys.stderr.write("channel 0: open failed: connect failed: Connection refused\nstdio forwarding failed\n")
elif what == "prohibited":
    sys.stderr.write("channel 0: open failed: administratively prohibited: open failed\nstdio forwarding failed\n")
elif what == "no login":
    sys.stderr.write("ssh: connect to host hub port 22: Connection timed out\n")
sys.exit(255)
PY
chmod +x "$T/bin/systemctl" "$T/bin/ssh"
REPO="$REPO" T="$T" HOME="$T/home" XDG_CONFIG_HOME="" PATH="$T/bin:$PATH" python3 - <<'PY'
import contextlib, importlib.util, io, json, os, socket, subprocess, sys, threading, time
repo, T = os.environ["REPO"], os.environ["T"]
tool = repo + "/tools/tunnel-watch.py"
spec = importlib.util.spec_from_file_location("tunnel_watch", tool)
watch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(watch)
passed = failed = 0


def check(name, got, want):
    global passed, failed
    if got == want:
        passed += 1
        print("ok   " + name)
    else:
        failed += 1
        print("FAIL %s\n     got  %r\n     want %r" % (name, got, want))


class Clock:
    """`time` as the tool sees it."""
    def __init__(self):
        self.now, self.slept = 100000.0, []

    def monotonic(self):
        return self.now

    def sleep(self, seconds):
        self.slept.append(seconds)
        self.now += seconds
        if len(self.slept) >= self.enough:
            raise KeyboardInterrupt


clock = watch.time = Clock()
watch.PATIENCE, watch.LOGIN = 0.5, 0.5
SSH = T + "/bin/ssh -N -o ServerAliveInterval=30 "


def unit(name, command, state="active", age=3600):
    with open("%s/units/%s" % (T, name), "w") as f:
        f.write("%s\n%d\n%s\n" % (state, (clock.now - age) * 1e6, command))


def there(port, what):
    with open("%s/there/%d" % (T, port), "w") as f:
        f.write(what)


def clear():
    for name in os.listdir(T + "/units"):
        os.remove(T + "/units/" + name)
    calls()


def calls():
    try:
        with open(T + "/calls") as f:
            return f.read().splitlines()
    except FileNotFoundError:
        return []
    finally:
        with contextlib.suppress(FileNotFoundError):
            os.remove(T + "/calls")


def quietly(act, *args):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        got = act(*args)
    return got, out.getvalue().splitlines()


def server(how):
    """A port of this machine, as ssh -L makes one."""
    listener = socket.create_server(("127.0.0.1", 0))

    def serve():
        while True:
            near, _ = listener.accept()
            if how == "silent":
                kept.append(near)
                continue
            if how == "answers":
                near.recv(1000)
                near.sendall(b"HTTP/1.1 200 OK\r\n\r\n")
            near.close()
    threading.Thread(target=serve, daemon=True).start()
    return listener.getsockname()[1]


kept = []
answers, silent, hangs_up = server("answers"), server("silent"), server("hangs up")
with socket.socket() as probe:
    probe.bind(("127.0.0.1", 0))
    nobody = probe.getsockname()[1]
LEFT = SSH + "-L %d:127.0.0.1:7700 hub"
RIGHT = SSH + "-R 127.0.0.1:%d:127.0.0.1:4000 hub"

# ---- one look at every tunnel --------------------------------------------------
print("== check")
cases = [("a", LEFT % answers, "works"),
         ("b", LEFT % silent, "no answer through port %d" % silent),
         ("c", LEFT % hangs_up, "no server behind port %d on the other machine" % hangs_up),
         ("d", LEFT % nobody, "nothing listens on port %d here" % nobody)]
for port, (what, text) in enumerate([
        ("answers", "works"), ("silent", "no answer through port 25001 there"),
        ("hangs up", "no server behind port 25002 on this machine"),
        ("refused", "nothing listens on port 25003 there"),
        ("prohibited", "the other machine does not let this one ask"),
        ("no login", "cannot log in to the other machine")], 25000):
    there(port, what)
    cases.append(("r%d" % port, RIGHT % port, text))
for name, command, _ in cases:
    unit("drsg-%s-tunnel.service" % name, command)
unit("drsg-z-tunnel.service", RIGHT % 25000, state="activating")
unit("drsg-keep-tunnels.service", "/usr/bin/env python3 tunnel-watch.py run")
unit("drsg-shell-tunnel.service", T + "/bin/ssh -N -D 1080 hub")
unit("other-tunnel.service", LEFT % nobody)
problem, lines = quietly(watch.check, None)
check("every way to fail has its own line", lines, [
    "drsg-%s-tunnel.service: %s" % (name, text) for name, _, text in cases]
    + ["drsg-z-tunnel.service: systemd says activating"])
check("and they are counted", problem, "9 of 11 tunnels do not work")
check("a check restarts nothing", calls(), [])

clear()
unit("drsg-tunnel.service", LEFT % answers)
unit("drsg-graph-tunnel.service", SSH + "-R 25000:127.0.0.1:4000 -R 25003:127.0.0.1:4001 hub")
check("one dead port of two makes a tunnel broken", quietly(watch.check, None),
      ("1 of 2 tunnels do not work", ["drsg-graph-tunnel.service: nothing listens on port 25003 there",
                                      "drsg-tunnel.service: works"]))
unit("drsg-graph-tunnel.service", T + "/bin/ssh -fNT -p 2222 -i /k/id -L %d:127.0.0.1:1 -R [::1]:25000:127.0.0.1:4000 "
     "-o ServerAliveInterval=30 me@hub" % answers)
check("options may be written together", quietly(watch.check, None),
      ("", ["drsg-graph-tunnel.service: works", "drsg-tunnel.service: works"]))
with open(T + "/ssh-args") as f:
    asked = json.load(f)
check("the question logs in as the tunnel does, and forwards nothing else", asked, [
    "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ControlMaster=no", "-o", "ControlPath=none",
    "-o", "LogLevel=ERROR", "-p", "2222", "-i", "/k/id", "-o", "ServerAliveInterval=30",
    "-W", "[::1]:25000", "me@hub"])

# ---- what gets a restart -------------------------------------------------------
print("== rounds")


def rounds(count, step=10):
    """Restarted units and printed lines of that many rounds of one watch."""
    global service
    lines, soon = [], None
    for _ in range(count):
        soon, said = quietly(service.round)
        lines += said
        clock.now += step
    return soon, calls(), lines


def alone(command, **more):
    global service
    clear()
    service = watch.Watch()
    unit("drsg-tunnel.service", command, **more)


RESTART = ["restart --no-block drsg-tunnel.service"]
alone(RIGHT % 25003)
check("one failure is asked again soon, not acted on", rounds(1), (True, [], []))
check("the second one restarts", rounds(1),
      (False, RESTART, ["drsg-tunnel.service: nothing listens on port 25003 there; restarting it"]))
there(25003, "answers")
check("a tunnel that works again says so once", rounds(3), (False, [], ["drsg-tunnel.service: works"]))
there(25003, "refused")
rounds(1)
there(25003, "answers")
rounds(1)
there(25003, "refused")
check("failures count only in a row", rounds(1), (True, [], []))

for name, command, restarted in [
        ("silent, this end", LEFT % silent, RESTART), ("silent, that end", RIGHT % 25001, RESTART),
        ("nothing listens here", LEFT % nobody, RESTART),
        ("no server behind -L", LEFT % hangs_up, []), ("no server behind -R", RIGHT % 25002, []),
        ("prohibited", RIGHT % 25004, []), ("no login", RIGHT % 25005, []), ("works", RIGHT % 25000, [])]:
    alone(command)
    check("restarted or not: " + name, rounds(3)[1], restarted)
alone(RIGHT % 25002)
check("a lasting problem is printed once", rounds(3)[2],
      ["drsg-tunnel.service: no server behind port 25002 on this machine"])
for state, restarted in [("inactive", []), ("activating", []), ("deactivating", [])]:
    alone(RIGHT % 25003, state=state)
    check("left to systemd or to the user: " + state, rounds(3), (False, [], []))
alone(RIGHT % 25003, state="failed")
check("systemd gave up", rounds(2),
      (False, RESTART, ["drsg-tunnel.service: systemd gave up on it; restarting it"]))
alone(RIGHT % 25003, age=20)
check("a tunnel that has just started may still be logging in", rounds(1), (False, [], []))

alone(RIGHT % 25003)
start, at = clock.now, []
while clock.now < start + 1200:
    if rounds(1)[1]:
        at.append(int(clock.now - 10 - start))
check("restarts that do not help come ever more seldom", at, [10, 70, 190, 430, 730, 1030])
there(25003, "answers")
rounds(1)
there(25003, "refused")
clock.now += 300
check("and start over once the tunnel worked", (rounds(2)[1], rounds(5)[1], rounds(1)[1]), (RESTART, [], RESTART))
there(25003, "refused")

# ---- the service ---------------------------------------------------------------
print("== service")
alone(RIGHT % 25003)


def serve(rounds_wanted):
    clock.slept, clock.enough = [], rounds_wanted
    out = io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.suppress(KeyboardInterrupt):
        watch.run(None)
    return clock.slept, out.getvalue().splitlines()


check("ten seconds after a first failure, else a minute", serve(3)[0], [10, 60, 10])
open(T + "/no-bus", "w").close()
check("trouble with systemctl does not end it", serve(2), (
    [60, 60], ["ERROR: systemctl --user list-unit-files: Failed to connect to bus: Operation not permitted"] * 2))


def cli(*args):
    done = subprocess.run([sys.executable, tool, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    return done.returncode, done.stdout, done.stderr


check("nor does it look like a tunnel problem", cli("check"),
      (1, "", "ERROR: systemctl --user list-unit-files: Failed to connect to bus: Operation not permitted\n"))
os.remove(T + "/no-bus")
clear()
NONE = (1, "", "ERROR: no tunnel here: no systemd user service drsg-*tunnel*.service runs ssh with -L or -R\n")
check("nothing to check", cli("check"), NONE)
check("nothing to watch", cli("install"), NONE)
file = T + "/home/.config/systemd/user/drsg-keep-tunnels.service"
check("and nothing written", os.path.exists(file), False)
unit("drsg-tunnel.service", LEFT % answers)
unit("drsg-graph-tunnel.service", RIGHT % 25000)
check("check when all is well", cli("check"),
      (0, "drsg-graph-tunnel.service: works\ndrsg-tunnel.service: works\n", ""))
check("install", cli("install"), (0, "watching 2 tunnel(s): drsg-graph-tunnel.service, drsg-tunnel.service\n"
                                     "log: journalctl --user -u drsg-keep-tunnels\n", ""))
SERVICE = """[Unit]
Description=Restart SSH tunnels that carry nothing
[Service]
ExecStart=/usr/bin/env python3 "%s" run
Restart=always
RestartSec=10
[Install]
WantedBy=default.target
""" % tool
with open(file) as f:
    check("its unit file", f.read(), SERVICE)
STARTED = ["daemon-reload", "enable drsg-keep-tunnels.service", "restart drsg-keep-tunnels.service"]
check("it is started", calls(), STARTED)
check("install again takes the new version", (cli("install")[0], calls()), (0, STARTED))
check("uninstall", cli("uninstall"), (0, "removed drsg-keep-tunnels.service; the tunnels keep running\n", ""))
check("it is stopped and gone", (calls(), os.path.exists(file)),
      (["disable --now drsg-keep-tunnels.service", "daemon-reload"], False))
check("uninstall twice", cli("uninstall"), (1, "", "ERROR: drsg-keep-tunnels.service is not installed\n"))

print("tunnel-watch: %d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
PY
