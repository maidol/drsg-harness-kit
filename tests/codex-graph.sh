#!/usr/bin/env bash
# A Codex session starts the project's code-graph daemon when it is down, as a
# Claude Code session does. The real codegraph.sh with a stand-in for drsg.
# The last line is "PASS n".
set -u
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import atexit, glob, json, os, shutil, signal, socket, subprocess, sys, time

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
total = failed = 0
DRSG = """#!%s
import http.server, os, sys, time
word = lambda name: sys.argv[sys.argv.index(name) + 1]
lock = open(word("--db") + "/LOCK", "w")
open(%r, "a").write("%%d %%s\\n" %% (os.getpid(), word("--dir")))
time.sleep(float(open(%r).read()))
class Daemon(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
    def do_POST(self):      # plane.list: the plane is there, folded up to no commit
        self.do_GET()
        self.wfile.write(b'{"result": [{"name": "app", "properties": {}}]}')
    def log_message(self, *args):
        pass
host, port = word("--addr").split(":")
http.server.HTTPServer((host, int(port)), Daemon).serve_forever()
""" % (sys.executable, T + "/started", T + "/delay")


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as stream:
        stream.write(text)


def check(name, got, want):
    global total, failed
    total += 1
    failed += got != want
    print("ok   " + name if got == want else "FAIL %s\n     got  %r\n     want %r" % (name, got, want))


def started():
    """[(pid, repository)] of every daemon so far."""
    if not os.path.exists(T + "/started"):
        return []
    return [(int(line.split()[0]), line.split()[1]) for line in open(T + "/started")]


def alive(pid):
    try:
        return open("/proc/%d/stat" % pid).read().rsplit(")", 1)[1].split()[0] != "Z"
    except OSError:
        return False


def stop():
    for pid, _ in started():
        if alive(pid):
            os.kill(pid, signal.SIGKILL)
        while alive(pid):
            time.sleep(0.02)


def until(test, seconds):
    end = time.time() + seconds
    while not test() and time.time() < end:
        time.sleep(0.05)
    return bool(test())


def repository(name, graph=True):
    path = T + "/" + name
    os.makedirs(path)
    subprocess.run(["git", "init", "-q", path], check=True)
    subprocess.run(["git", "-C", path, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q",
                    "--allow-empty", "-m", "first"], check=True)
    if graph:
        with socket.socket() as free:
            free.bind(("127.0.0.1", 0))
            port = free.getsockname()[1]
        os.makedirs(path + "/graph.drsg")
        write(path + "/.mcp.json", json.dumps({"mcpServers": {"drsg-watch": {
            "url": "http://127.0.0.1:%d/mcp" % port, "headers": {"Authorization": "Bearer " + "fake"}}}}))
    return path


atexit.register(stop)
APP, PLAIN, OTHER = repository("app"), repository("plain", graph=False), repository("other")
INNER = repository("app/vendor/lib")     # a clone in the project: what it brings along must not run
write(T + "/bin/drsg", DRSG)
os.chmod(T + "/bin/drsg", 0o755)
write(T + "/delay", "0")
write(T + "/mem/codex.json", json.dumps({"projects": [APP, PLAIN]}))
ENV = {"PATH": os.environ["PATH"], "HOME": T + "/home", "DRSG_MEM_DIR": T + "/mem", "XDG_STATE_HOME": T + "/state",
       "DRSG_CODE_BIN": T + "/bin/drsg", "CODEGRAPH_RULES_TEMPLATE": TOOLS + "/templates/codegraph-rules.md",
       "PYTHONDONTWRITEBYTECODE": "1", "CLAUDE_PROJECT_DIR": "/outer"}
SHELL = TOOLS + "/codegraph.sh"
ADDRESS = json.load(open(APP + "/.mcp.json"))["mcpServers"]["drsg-watch"]["url"]


def begin(directory=APP, source="startup", env=ENV, **more):
    """What a Codex session that starts there shows on the terminal."""
    payload = dict({"session_id": "s1", "hook_event_name": "SessionStart", "cwd": directory, "source": source}, **more)
    done = subprocess.run([sys.executable, TOOLS + "/codex-hook.py", "SessionStart"], input=json.dumps(payload),
                          text=True, capture_output=True, cwd=directory, env=env, timeout=30)
    return json.loads(done.stdout).get("systemMessage", "") if done.stdout.strip() else ""


def restarted():
    return ("code graph: daemon was down, restarted — started pid %d — %s, repo=%s, db=%s/graph.drsg, plane=app"
            % (started()[-1][0] if started() else 0, ADDRESS, APP, APP))


def new(directory=APP, **more):
    """(what it says, how many daemons it started)."""
    before = len(started())
    return begin(directory, **more), len(started()) - before


said = begin(INNER)
check("a session starts the daemon and says so", said, restarted())
check("that of the project, not of a repository inside it", [path for _, path in started()], [APP])
check("a daemon that runs is left alone, and nothing is said", new(), ("", 0))
stop()
for source in ("clear", "compact"):
    check("not after " + source, new(source=source), ("", 0))
check("not for a sub-agent", new(agent_id="a1"), ("", 0))
got = new(source="resume")
check("a resumed session does", got, (restarted(), 1))
stop()
check("a project without a code graph", new(PLAIN), ("", 0))
check("a repository that does not use Codex with the kit", new(OTHER), ("", 0))
check("without a drsg binary it says why", begin(env=dict(ENV, DRSG_CODE_BIN=T + "/none")),
      "code graph: plane app is NOT being served (ERROR: no drsg binary at '%s/none' — %s does not build one itself, so name "
      "the one to run:) — drsg-watch tools will fail; run `%s start --dir %s`. Say so rather than answering structural "
      "questions from grep alone." % (T, APP, SHELL, APP))
write(T + "/delay", "11")
REAL, TOOLS = TOOLS, shutil.copytree(TOOLS, T + "/tools")
write(TOOLS + "/templates/hooks/session_start.py", "import sys, time\nsys.stdin.read()\ntime.sleep(4)\n"
      "print('{\"systemMessage\": \"briefing\"}')\n")
before = time.time()
got = new()
took, TOOLS = time.time() - before, REAL
check("a slow start is waited for next to the other scripts, not after them", (got[0].split("\n"), took < 11),
      (["briefing", "code graph: the daemon is still starting; until then the graph tools fail. See `%s/tools/codegraph.sh "
        "status --dir %s`." % (T, APP)], True))
def noted():
    """The pid codegraph.sh wrote down: the last thing it does for a start."""
    found = glob.glob(T + "/state/drsg/codegraph/app-*/pid")
    return int(open(found[0]).read() or 0) if found else 0


check("and goes on by itself to the end", got[1] == 1 and until(lambda: noted() == started()[-1][0], 12), True)
stop()
write(T + "/delay", "0")
claude = subprocess.run(["bash", SHELL, "hook", "--dir", APP], text=True, capture_output=True, env=ENV).stdout
check("Claude Code's guard still checks the setup", "daemon was down, restarted" in claude and "Also wrong:" in claude, True)
print("FAILED %d of %d" % (failed, total) if failed else "PASS %d" % total)
sys.exit(bool(failed))
PY
