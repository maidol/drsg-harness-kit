#!/usr/bin/env bash
# codex-endpoint.py with a stand-in endpoint and the real Codex, in a home directory of
# its own. The last line is "PASS n/n".
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CODEX="$(type -P codex || true)"
if [ -z "$CODEX" ]; then echo "SKIP codex-endpoint: no codex"; exit 0; fi
T="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$T"' EXIT
TOOLS="$(cd "$HERE/../tools" && pwd)" T="$T" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import http.server, json, os, pty, stat, subprocess, sys, threading, tomllib

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
HOME, CODEX, KEY = T + "/home", T + "/home/.codex", "fake-key-1"
OURS, CONFIG = CODEX + "/drsg-endpoint", CODEX + "/config.toml"
os.makedirs(CODEX)
os.makedirs(HOME + "/work")
# A proxy that does not work: an endpoint on this machine is asked directly.
# Codex itself needs no_proxy for that.
ENV = {"PATH": os.environ["PATH"], "HOME": HOME, "PYTHONDONTWRITEBYTECODE": "1",
       "http_proxy": "http://127.0.0.1:1", "no_proxy": "127.0.0.1"}
total = good = 0
seen, outputs, MODELS = [], [], {}


def check(name, got, want):
    global total, good
    total += 1
    good += got == want
    print("ok   " + name if got == want else "FAIL %s\n     got  %r\n     want %r" % (name, got, want))


class Endpoint(http.server.BaseHTTPRequestHandler):
    def answer(self, code, body=b"{}", **headers):
        self.send_response(code)
        for name, value in headers.items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        right = self.headers.get("Authorization") == "Bearer " + KEY
        seen.append((self.path, right))
        if self.path == "/moved/models":
            return self.answer(302, Location="/v1/models")
        if self.path == "/broken/models":
            return self.answer(500)
        if self.path == "/page/models":
            return self.answer(200, b"<html>")
        if self.path != "/v1/models":
            return self.answer(404)
        self.answer(200 if right else 401, json.dumps({"data": list(MODELS.values())}).encode())

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        seen.append((self.path, self.headers.get("Authorization") == "Bearer " + KEY, body["model"]))
        self.answer(400, b'{"error": {"message": "stub"}}')

    def log_message(self, *_args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Endpoint)
threading.Thread(target=server.serve_forever, daemon=True).start()
HOST = "127.0.0.1:%d" % server.server_port
URL = "http://%s/v1" % HOST


def offer(*names, **sizes):
    MODELS.clear()
    MODELS.update({name: {"id": name, **({"context_length": sizes[name]} if name in sizes else {})} for name in names})


def run(*args, key="", **env):
    done = subprocess.run([sys.executable, TOOLS + "/codex-endpoint.py", *args], input=key + "\n", text=True,
                          capture_output=True, env=dict(ENV, **env))
    outputs.append(done.stdout + done.stderr)
    return "%s= %d" % (done.stdout + done.stderr, done.returncode)


def put(path, text):
    with open(path, "w", encoding="utf-8") as stream:
        stream.write(text)


def get(path):
    with open(path, encoding="utf-8") as stream:
        return stream.read()


def menu():
    done = subprocess.run(["codex", "debug", "models"], capture_output=True, text=True, env=ENV)
    return [(m["slug"], m["context_window"]) for m in json.loads(done.stdout)["models"] if m["visibility"] == "list"]


BEFORE = '''# my notes
model = "gpt-5.5"  # the one I like
approval_policy = "on-request"
project_doc_max_bytes = 131072  # drsg-harness-kit
model_provider = "mine"

[model_providers.mine]
name = "mine"
base_url = "http://127.0.0.1:9/v1"
env_key = "MY_KEY"

# drsg-harness-kit
[mcp_servers.drsg]
url = "http://127.0.0.1:7711/mcp"
'''
put(CONFIG, BEFORE)
offer("gpt-5.5", "big", "small", big=300000)
SIZE = dict((m["slug"], m["context_window"]) for m in json.loads(subprocess.run(
    ["codex", "debug", "models", "--bundled"], capture_output=True, env=ENV).stdout)["models"])["gpt-5.5"]
LAST = "restart Codex, then choose with /model; its background server: codex app-server daemon stop\n= 0"

# 1. What is refused. Nothing is changed.
check("not a URL", run("set", "localhost:3458/v1", key=KEY), "ERROR: URL is like https://host/v1, without a user name or a query\n= 1")
check("http to another machine", run("set", "http://gateway.invalid/v1", key=KEY),
      "ERROR: the key would cross the network unencrypted; use https, or --plain-http inside a network you trust\n= 1")
check("no key", run("set", URL), "ERROR: no key, or one with spaces or characters that do not belong in it\n= 1")
check("a wrong key", run("set", URL, key="other"), "ERROR: the endpoint refused the key (HTTP 401)\n= 1")
check("nobody there", run("set", "http://127.0.0.1:1/v1", key=KEY),
      "ERROR: no answer from http://127.0.0.1:1/v1 (ConnectionRefusedError)\n= 1")
check("an endpoint in trouble", run("set", "http://%s/broken" % HOST, key=KEY),
      "ERROR: http://%s/broken/models answered HTTP 500\n= 1" % HOST)
seen.clear()
check("one that sends elsewhere", run("set", "http://%s/moved" % HOST, key=KEY),
      "ERROR: http://%s/moved/models answered HTTP 302\n= 1" % HOST)
check("the key does not follow", seen, [("/moved/models", True)])
for where in "none", "page":
    url = "http://%s/%s" % (HOST, where)
    check("no list of models (%s)" % where, run("set", url, key=KEY),
          "ERROR: the endpoint has no list of models at %s/models; name one with --model\n= 1" % url)
check("a model it does not have", run("set", URL, "--model", "huge", key=KEY),
      "ERROR: the endpoint has no model huge; it has: big, gpt-5.5, small\n= 1")
check("without codex", run("set", URL, key=KEY, PATH="/usr/bin:/bin") if not os.path.exists("/usr/bin/codex") else "",
      "ERROR: codex debug models gave no list; codex is not installed, or too old for this\n= 1"
      if not os.path.exists("/usr/bin/codex") else "")
put(CONFIG, "# BEGIN CCR managed profile\nmodel = \"m\"\n# END CCR managed profile\n")
check("a part that the gateway manages", run("set", URL, key=KEY),
      "ERROR: claude-code-router manages a part of %s and would write over this; turn off its Codex profile first\n= 1" % CONFIG)
put(CONFIG, 'model = """\ngpt-5.5"""\n')
check("a layout it cannot edit", run("set", URL, key=KEY),
      "ERROR: %s has a layout this cannot edit safely; nothing was changed\n= 1" % CONFIG)
put(CONFIG, BEFORE)
os.makedirs(T + "/old")
put(T + "/old/codex", "#!/bin/sh\n[ \"$3\" = --bundled ] && exec '%s' \"$@\"\necho '{\"models\": []}'\n" % os.popen("command -v codex").read().strip())
os.chmod(T + "/old/codex", 0o755)
check("a Codex that does not take the list", run("set", URL, key=KEY, PATH=T + "/old:" + ENV["PATH"]),
      "ERROR: this Codex does not take the list of models; update Codex\n= 1")
check("nothing to show, renew or remove", [run(name) for name in ("status", "models", "off")], [
    "ERROR: no endpoint is set\n= 1", "ERROR: no endpoint is set; see codex-endpoint.py set\n= 1",
    "ERROR: no endpoint is set\n= 1"])
check("nothing was changed", (get(CONFIG), os.path.exists(OURS)), (BEFORE, False))

# 2. One command, and Codex uses the endpoint.
check("set", run("set", URL + "/", key=KEY), """Codex uses %s: 3 model(s), gpt-5.5 to begin with
note: the endpoint does not say how much context these take, 200000 is assumed: small
      correct context_window and max_context_window in %s/models.json; they are kept
%s""" % (URL, OURS, LAST))
ACTIVE = BEFORE.replace('model = "gpt-5.5"  # the one I like', 'model = "gpt-5.5"').replace('"mine"\n\n', '"drsg-endpoint"\n\n')
ACTIVE = 'model_catalog_json = "%s/models.json"\n' % OURS + ACTIVE + """
# drsg-harness-kit
[model_providers.drsg-endpoint]
name = "%s"
base_url = "%s"
wire_api = "responses"

# drsg-harness-kit
[model_providers.drsg-endpoint.auth]
command = "cat"
args = ["%s/api.key"]
""" % (HOST, URL, OURS)
check("only its own lines are new", get(CONFIG), ACTIVE)
check("only the user can read the files", {name: oct(stat.S_IMODE(os.stat(path).st_mode)) for name, path in (
    ("dir", OURS), ("key", OURS + "/api.key"), ("state", OURS + "/state.json"))}, {"dir": "0o700", "key": "0o600", "state": "0o600"})
check("/model lists all of it", menu(), [("big", 300000), ("gpt-5.5", SIZE), ("small", 200000)])
seen.clear()
subprocess.run(["codex", "exec", "--skip-git-repo-check", "-m", "small", "hi"], stdin=subprocess.DEVNULL,
               capture_output=True, env=ENV, cwd=HOME + "/work", timeout=60)
check("Codex sends the key and the model", ("/v1/responses", True, "small") in seen, True)
check("status", run("status"), "%s: ok\n3 model(s) in /model, gpt-5.5 to begin with\n= 0" % URL)

NOTE = "note: a proxy is set here, and Codex would ask it for %s and hang; add 127.0.0.1 to no_proxy" % HOST
check("a proxy that Codex would ask", run("status", no_proxy=""), "%s: ok\n%s\n3 model(s) in /model, gpt-5.5 to begin with\n= 0" % (URL, NOTE))
check("the same with set", NOTE in run("set", URL, no_proxy="").splitlines(), True)

# 3. Later: other models, a size that was corrected, another key.
listed = json.loads(get(OURS + "/models.json"))
listed["models"][2].update(context_window=64000, max_context_window=64000)
put(OURS + "/models.json", json.dumps(listed))
offer("big", "new", "small", big=300000, new=100000)
check("status sees other models", run("status").splitlines()[2], "note: the endpoint has other models by now; run codex-endpoint.py models")
check("models", run("models"), """3 model(s) from %s
note: gpt-5.5, the model Codex begins with, is not among them; choose another with /model
restart Codex to see them
= 0""" % URL)
check("the corrected size stays", menu(), [("big", 300000), ("new", 100000), ("small", 64000)])
check("again, with the key from before, and a model", run("set", URL, "--model", "new").splitlines()[0],
      "Codex uses %s: 3 model(s), new to begin with" % URL)
check("nothing is there twice", get(CONFIG), ACTIVE.replace('model = "gpt-5.5"', 'model = "new"'))
KEY = "fake-key-2"
check("a key that is not valid any more", [run("status"), run("models")], ["ERROR: the endpoint refused the key (HTTP 401)\n= 1"] * 2)
check("a new key", run("set", URL, key=KEY).splitlines()[0], "Codex uses %s: 3 model(s), new to begin with" % URL)
main, side = pty.openpty()
asked = subprocess.Popen([sys.executable, TOOLS + "/codex-endpoint.py", "set", URL], stdin=side, stdout=side, stderr=side,
                         env=ENV, start_new_session=True, preexec_fn=lambda: __import__("fcntl").ioctl(0, __import__("termios").TIOCSCTTY, 0))
os.close(side)
shown = b""
while b": " not in shown:
    shown += os.read(main, 1000)
os.write(main, KEY.encode() + b"\n")
asked.wait(60)
shown += os.read(main, 10000)
outputs.append(shown.decode())
check("a terminal is asked", shown.decode().splitlines()[0], "API key (not shown; Enter keeps the one from before): ")
subprocess.run([sys.executable, TOOLS + "/codex_config.py", "refresh"], env=ENV, capture_output=True)
check("the kit's own refresh leaves it", tomllib.loads(get(CONFIG))["model_provider"], "drsg-endpoint")

# 4. Off.
check("off", run("off"), """removed %s, its key and its list of models; config.toml is as it was before
restart Codex; its background server: codex app-server daemon stop
= 0""" % URL)
check("everything is as before", (sorted(get(CONFIG).splitlines()), tomllib.loads(get(CONFIG)) == tomllib.loads(BEFORE),
                                  os.path.exists(OURS)), (sorted(BEFORE.splitlines()), True, False))
os.unlink(CONFIG)
check("no config.toml before, and no list", run("set", "http://%s/none" % HOST, "--model", "only", key=KEY).splitlines()[0::3], [
    "Codex uses http://%s/none: 1 model(s), only to begin with" % HOST,
    "note: the key was not tried, because the endpoint has no list of models"])
check("its one model", menu(), [("only", 200000)])
check("models without a list keeps it", (run("models").splitlines()[0], menu()), ("1 model(s) from http://%s/none" % HOST, [("only", 200000)]))
check("none after", (run("off")[-3:], os.path.exists(CONFIG)), ("= 0", False))
# The user chose another provider by hand in the meantime.
put(CONFIG, BEFORE)
run("set", URL, key=KEY)
put(CONFIG, get(CONFIG).replace('model_provider = "drsg-endpoint"', 'model_provider = "mine"').replace('model = "big"', 'model = "x"'))
check("another provider by now", [run("status"), run("models")],
      ["ERROR: config.toml names another model_provider now; set %s again, or off\n= 1" % URL] * 2)
run("off")
left = tomllib.loads(get(CONFIG))
check("that choice stays", (left["model"], left["model_provider"], "model_catalog_json" in left, list(left["model_providers"])),
      ("x", "mine", False, ["mine"]))
check("the key is in no output and not in config.toml", [text for text in outputs + [ACTIVE] if "fake-key" in text], [])
server.shutdown()
print("PASS %d/%d" % (good, total) if good == total else "FAILED %d of %d" % (total - good, total))
sys.exit(good != total)
PY
