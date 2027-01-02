#!/usr/bin/env python3
"""Two machines, one memory daemon, so that projects here and there can send each
other Events (README, "Reviewer and executor on two machines").

On the machine WITHOUT the daemon, behind an SSH tunnel:
  remote.py join NAME [--addr HOST:PORT]   the daemon's token comes on stdin
  remote.py status                         is the daemon reachable, which projects are here
NAME is this machine's name in the graph: its projects are stored as NAME:/path.

That machine can work for a reviewer of its own instead, with a memory of its own:
  remote.py use local [--reviewer DIR]     DIR is needed the first time only
  remote.py use hub                        back to the other machine's reviewer and memory
Both memories are kept and nothing is copied between them. Everything here switches at
once, so close the agents first.

A code graph stays with its repository; the other machine asks it through a tunnel:
  remote.py share-graph DIR --to HOST      on the repository's machine; HOST is an SSH name
  remote.py drop-graph NAME:/path          on the other one: forget it
(`add-graph` is the other end of share-graph and is not run by hand.)
"""
import argparse
import getpass
import hashlib
import importlib.util
import ipaddress
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import drsg_rpc
import project_registry

NAME = re.compile(r"[a-z0-9][a-z0-9._-]*")
ADDRESS = re.compile(r"([a-z0-9][a-z0-9._-]*):(/[^\x00-\x1f]*)")
PORTS = range(20000, 30000)     # below the range outgoing connections take theirs from
ADD = "python3 ~/.drsg-memory/tools/remote.py add-graph"
LOCAL = "DRSG_LOCAL"            # =1 in the env file: this machine, though joined, uses its own daemon
OURS = ("DRSG_TOKEN", "DRSG_API", "DRSG_PLANE", "DRSG_MEM_ADDR", "DRSG_HOST")


def memory_dir():
    return os.environ.get("DRSG_MEM_DIR") or os.path.join(os.path.expanduser("~"), ".drsg-memory")


def read_env(path):
    try:
        with open(path, encoding="utf-8") as stream:
            return [line.rstrip("\n") for line in stream]
    except FileNotFoundError:
        return []


def value(lines, name):
    return next((line.split("=", 1)[1].strip() for line in lines if line.startswith(name + "=")), "")


def save(path, text):
    fd, temporary = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".new.")   # mode 0600
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        stream.write(text)
    os.replace(temporary, path)


def loopback(addr):
    host = addr.rpartition(":")[0].strip("[]")
    try:
        return host == "localhost" or ipaddress.ip_address(host).is_loopback
    except ValueError:
        return False


def paths(api, token):
    """Project paths of the daemon; RuntimeError says why there are none to read."""
    try:
        out = drsg_rpc.rpc(api, token, "plane.cypher",
                           {"plane": "memory", "query": "MATCH (p:Project) RETURN p.path", "params": {}})
    except Exception as exc:
        raise RuntimeError("no answer from %s (%s): is the SSH tunnel up?" % (api, type(exc).__name__))
    if "error" in out:
        if out["error"].get("code") == -32001:
            raise RuntimeError("the daemon at %s refused the token" % api)
        raise RuntimeError("the daemon at %s has no memory plane yet; run setup.sh on its machine first (%s)"
                           % (api, out["error"].get("message")))
    return [row[0] for row in out["result"].get("rows", []) if row and isinstance(row[0], str)]


def join(args):
    if not NAME.fullmatch(args.name) or args.name == "hub":
        return "NAME is lower-case letters, digits, dots, dashes and underscores, and not hub"
    if not re.fullmatch(r"[^\s/]+:\d+", args.addr):
        return "--addr is HOST:PORT"
    if not loopback(args.addr) and not args.plain_http:
        return ("%s is not a loopback address: the token and every Event would cross the network "
                "unencrypted. Use an SSH tunnel, or --plain-http inside a VPN." % args.addr)
    env = os.path.join(memory_dir(), "env")
    lines = read_env(env)
    joined = value(lines, "DRSG_HOST")
    if value(lines, LOCAL) or switch_state()["moving"]:
        return "this machine uses a memory of its own now; run remote.py use hub first"
    if joined and joined != args.name:
        return "this machine already joined as %s; its projects are stored under that name" % joined
    if not joined and os.path.exists(os.path.join(memory_dir(), "memory.drsg")):
        return ("this machine has a memory daemon of its own (%s). Move that directory away first; "
                "its projects have to be set up again after joining." % memory_dir())
    token = (getpass.getpass("token of the daemon: ") if sys.stdin.isatty() else sys.stdin.readline()).strip()
    if not token:
        return "no token on stdin"
    api = "http://%s/rpc" % args.addr
    try:
        taken = [path for path in paths(api, token) if path.startswith(args.name + ":/")]
    except RuntimeError as exc:
        return str(exc)
    if taken and not joined and not args.again:
        return ("%s is already the name of a machine with %d project(s) here. Take another name, or "
                "pass --again when this is that machine." % (args.name, len(taken)))
    kept = [line for line in lines if line.split("=", 1)[0] not in OURS and "=" in line]
    values = zip(OURS, (token, api, "memory", args.addr, args.name))
    os.makedirs(memory_dir(), exist_ok=True)
    save(env, "\n".join(["%s=%s" % pair for pair in values] + kept) + "\n")
    print("joined %s as %s (token saved in %s, not shown)" % (args.addr, args.name, env))
    print("next: ./setup.sh --project DIR [--codex] [--dsh] [--antigravity]")
    return ""


def status(_args):
    lines = read_env(os.path.join(memory_dir(), "env"))
    name, api = value(lines, "DRSG_HOST"), value(lines, "DRSG_API")
    if not name:
        return "this machine did not join another one's daemon"
    try:
        found = paths(api, value(lines, "DRSG_TOKEN"))
    except RuntimeError as exc:
        return str(exc)
    moving = switch_state()["moving"]
    if moving:
        return "a switch was interrupted; run remote.py use hub, or remote.py use local"
    if value(lines, LOCAL):
        if not own_daemon_runs():
            return "what answers at %s is not this machine's own daemon; run remote.py use hub, then use local" % api
        print("machine %s, its own daemon %s: ok" % (name, api))
        print("reviewer %s; the other machine's is back with remote.py use hub" % reviewer_now())
    else:
        print("machine %s, daemon %s: ok" % (name, api))
    for path in sorted(path for path in found if project_registry.local_path(path, name)):
        print("  " + path)
    return ""


# ---- a reviewer and a memory of this machine's own ----------------------------
# Its own daemon takes over the address and the token of the tunnel. So nothing in a
# project or in an agent's settings changes, and never do some of them use one memory
# and some the other: whoever listens on that port is the memory of the whole machine.
def switch_file():
    return os.path.join(memory_dir(), "reviewer-switch.json")


def switch_state():
    """units: {tunnel service: enabled} that `local` stopped. hub: text of its
    commit-auth.json, None without one. local: address of the own reviewer. moving: the
    side a switch left, while it is under way."""
    state = {"units": {}, "hub": None, "local": None, "moving": None}
    try:
        with open(switch_file(), encoding="utf-8") as stream:
            state.update(json.load(stream))
    except FileNotFoundError:
        pass
    return state


def commit_auth():
    return os.path.join(memory_dir(), "commit-auth.json")


def reviewer_now():
    try:
        with open(commit_auth(), encoding="utf-8") as stream:
            return json.load(stream)["reviewer"]
    except (OSError, ValueError, KeyError, TypeError):
        return "(none)"


def agent_of(argv):
    """The agent a command line is a session of, or its server; "" for anything else."""
    name = os.path.basename(argv[0]) if argv else ""
    if name.startswith("node"):
        script = next((arg for arg in argv[1:] if not arg.startswith("-")), "")
        if "/@anthropic-ai/claude-code/" in script:
            return "claude"
        name = os.path.basename(script)
    if "/claude/versions/" in (argv[0] if argv else ""):
        return "claude"
    return name if name in ("claude", "codex", "agy", "dsh") else ""


def sessions():
    """[(pid, agent, directory)] of the agents that use this memory directory."""
    wanted, found = os.path.realpath(memory_dir()), {}
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            with open("/proc/%s/cmdline" % pid, "rb") as stream:
                agent = agent_of([os.fsdecode(arg) for arg in stream.read().split(b"\0") if arg])
            if not agent:
                continue
            with open("/proc/%s/environ" % pid, "rb") as stream:
                env = dict(os.fsdecode(line).split("=", 1) for line in stream.read().split(b"\0") if b"=" in line)
            uses = env.get("DRSG_MEM_DIR") or os.path.join(env.get("HOME", ""), ".drsg-memory")
            if os.path.realpath(uses) != wanted:
                continue
            with open("/proc/%s/stat" % pid) as stream:
                parent = int(stream.read().rsplit(")", 1)[1].split()[1])
            found[int(pid)] = parent, agent, os.readlink("/proc/%s/cwd" % pid)
        except (OSError, ValueError):       # another user's, or gone
            continue
    return [(pid, agent, cwd) for pid, (parent, agent, cwd) in sorted(found.items()) if parent not in found]


def serve(action):
    """serve.sh next to this file. What the caller's environment says is not taken."""
    env = {k: v for k, v in os.environ.items() if k not in ("DRSG_MEM_BIN", "DRSG_MEM_ADDR", "DRSG_MEM_TOKEN")}
    done = subprocess.run(["bash", os.path.join(os.path.dirname(os.path.abspath(__file__)), "serve.sh"), action],
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
    if done.returncode:
        raise RuntimeError("serve.sh %s: %s" % (action, done.stderr.strip() or "exit %d" % done.returncode))
    return done.stdout


def own_daemon_runs():
    return serve("status").startswith("running")


def answers(addr):
    host, _, port = addr.rpartition(":")
    try:
        socket.create_connection((host.strip("[]"), int(port)), 2).close()
    except OSError:
        return False
    return True


def wait(test, seconds):
    end = time.monotonic() + seconds
    while not test():
        if time.monotonic() > end:
            return False
        time.sleep(0.3)
    return True


def mark(local, binary=""):
    """Say in the env file which side this machine is on. serve.sh, install.sh and the hooks read it."""
    path = os.path.join(memory_dir(), "env")
    drop = (LOCAL,) + (("DRSG_MEM_BIN",) if binary else ())
    lines = [line for line in read_env(path) if line.split("=", 1)[0] not in drop]
    lines += ["DRSG_MEM_BIN=" + binary] if binary else []
    save(path, "\n".join(lines + ([LOCAL + "=1"] if local else [])) + "\n")


def settle(side, state, addr, binary=""):
    """Put this machine on `side`, from wherever an interrupted switch left it."""
    watch = beside("tunnel-watch")
    if side == "local":
        for unit in state["units"]:
            watch.systemctl("disable", unit)
            watch.systemctl("stop", unit)
        if value(read_env(os.path.join(memory_dir(), "env")), LOCAL) != "1" and \
                not wait(lambda: not answers(addr), 10):
            raise RuntimeError("something still listens on %s, perhaps a tunnel opened by hand; stop it first" % addr)
        mark(True, binary)
        serve("start")
        auth = json.dumps({"reviewer": state["local"]}, ensure_ascii=False) + "\n"
    else:
        if value(read_env(os.path.join(memory_dir(), "env")), LOCAL):
            serve("stop")
            mark(False)
        for unit, enabled in state["units"].items():
            if enabled:
                watch.systemctl("enable", unit)
            watch.systemctl("start", unit)
        auth = state["hub"]
    if auth is not None:
        save(commit_auth(), auth)
    elif os.path.exists(commit_auth()):
        os.remove(commit_auth())


def register(api, token, name, directories):
    """Projects Events can be sent to. Without this, one would be there after its first session only."""
    drsg_rpc.rpc(api, token, "plane.create", {"name": "memory"})        # an error when it exists
    there = paths(api, token)
    for directory in directories:
        address = "%s:%s" % (name, directory)
        if address not in there:
            drsg_rpc.rpc(api, token, "node.create", {
                "plane": "memory", "key": "%s@%s" % (os.path.basename(directory), name),
                "labels": ["Project"], "properties": {"path": address}})
    there = paths(api, token)
    return [d for d in directories if "%s:%s" % (name, d) not in there]


def waiting(api, token, name):
    """["project: summary"] of the open Events for this machine."""
    out = drsg_rpc.rpc(api, token, "plane.cypher", {"plane": "memory", "params": {"status": "open"}, "query":
                       "MATCH (p:Project)<-[:NOTIFY]-(e:Event) WHERE e.status = $status RETURN p.path, e.summary"})
    return sorted("%s: %s" % (path, str(summary)[:80]) for path, summary in out["result"]["rows"]
                  if project_registry.local_path(path, name))


def drsg_binary(lines):
    for path in (value(lines, "DRSG_MEM_BIN"), shutil.which("drsg") or "", os.path.expanduser("~/.local/bin/drsg"),
                 os.path.join(memory_dir(), "bin", "drsg")):
        if os.path.isabs(path) and os.access(path, os.X_OK):
            return path
    return ""


def use(args):
    lines, state = read_env(os.path.join(memory_dir(), "env")), switch_state()
    name, api, token = (value(lines, key) for key in ("DRSG_HOST", "DRSG_API", "DRSG_TOKEN"))
    addr, binary = value(lines, "DRSG_MEM_ADDR"), ""
    if not name:
        return "this machine did not join another one's daemon: its reviewer and its memory are its own already"
    here = state["moving"] or ("local" if value(lines, LOCAL) else "hub")
    target, reviewer = args.side, state["local"]
    if args.reviewer:
        if target == "hub":
            return "--reviewer goes with use local; the other machine's reviewer is not changed from here"
        directory = os.path.realpath(args.reviewer)
        if not os.path.isdir(directory):
            return "no directory %s" % args.reviewer
        reviewer = "%s:%s" % (name, directory)
    if target == "local" and not reviewer:
        return "--reviewer DIR is needed the first time: the project here whose sessions review"
    if target == here and not state["moving"] and (target == "hub" or reviewer == state["local"]):
        print("nothing to do: this machine is on that side already (reviewer %s)" % reviewer_now())
        return ""

    # What has to be in place. Nothing is changed before all of it is.
    open_now = sessions()
    if open_now:
        return "close these first, they use the memory that would go away:\n" + "\n".join(
            "  %s, pid %d, in %s" % (agent, pid, cwd) for pid, agent, cwd in open_now)
    if target == "local":
        binary = drsg_binary(lines)
        if not binary:
            return "no drsg binary for a daemon here; run ./install-drsg.sh in the kit first"
        if not loopback(addr):
            return "the daemon is at %s, which is not an address of this machine; only a tunnel can be switched" % addr
    if here == "hub" and not state["moving"]:
        watch, port = beside("tunnel-watch"), int(addr.rpartition(":")[2])
        if not any(("-L", port) in [(flag, near) for flag, _, near in forwards]
                   for _, _, _, forwards, _, _ in watch.tunnels()):
            return ("the tunnel to the other machine is no service drsg-*tunnel*.service here, so it could not be "
                    "opened again; make it one first (README, \"Reviewer and executor on two machines\")")
        state["units"] = {}
        for line in watch.systemctl("list-unit-files", watch.UNITS, "--no-legend", "--plain").splitlines():
            unit, enabled = line.split()[0], line.split()[1] == "enabled"
            active = "ActiveState=inactive" not in watch.systemctl("show", unit, "-p", "ActiveState")
            if enabled or active:
                state["units"][unit] = enabled
        try:
            with open(commit_auth(), encoding="utf-8") as stream:
                state["hub"] = stream.read()
        except FileNotFoundError:
            state["hub"] = None
    projects = []
    if target != here:
        try:
            projects = [project_registry.local_path(path, name) for path in paths(api, token)]
            left = waiting(api, token, name)
            ask = "%d open Event(s) stay behind, and are seen again only after switching back:\n  %s" % (
                len(left), "\n  ".join(left)) if left else ""
        except (RuntimeError, OSError, KeyError) as exc:
            ask = "whether Events for this machine are open there cannot be seen: %s" % exc
        if ask and not args.yes:
            print(ask, flush=True)
            if not sys.stdin.isatty():
                return "nothing was changed; pass --yes to switch all the same"
            if input("switch all the same? [y/N] ").strip().lower() not in ("y", "yes"):
                return "nothing was changed"

    before = dict(state)
    state.update(local=reviewer, moving=here)
    missing = []
    try:
        save(switch_file(), json.dumps(state, ensure_ascii=False) + "\n")
        settle(target, state, addr, binary)
        if target == "local":
            own = project_registry.local_path(reviewer, name)
            missing = register(api, token, name, sorted({own, *filter(None, projects)}))
            if own in missing:
                raise RuntimeError("the reviewer could not be registered in the memory here")
        elif not wait(lambda: reached(api, token), 20):
            paths(api, token)       # says why
        state["moving"] = None
        save(switch_file(), json.dumps(state, ensure_ascii=False) + "\n")
    except (RuntimeError, OSError, KeyboardInterrupt) as exc:
        why = str(exc) or "interrupted"
        before["moving"] = here
        try:
            settle(here, before, addr, binary)
            before["moving"] = None
            save(switch_file(), json.dumps(before, ensure_ascii=False) + "\n")
        except (RuntimeError, OSError) as second:
            return "%s\ngoing back failed as well: %s\nrun remote.py use %s again after repairing it" % (why, second, here)
        return "%s\nnothing was switched: this machine is as it was before" % why
    print("this machine now works for %s" % reviewer_now())
    print("new sessions use the memory %s" % ("of this machine" if target == "local" else "of the other machine"))
    for directory in missing:
        print("note: %s can be sent Events after its first session" % directory)
    if target == "local" and not os.path.exists(os.path.join(own, ".drsg", "env")):
        print("next: ./setup.sh --project %s" % own)
    return ""


def reached(api, token):
    try:
        paths(api, token)
    except RuntimeError:
        return False
    return True


# ---- code graphs --------------------------------------------------------------
def beside(name):
    """The tool of that name next to this file, whose name cannot be imported."""
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), name + ".py")
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def router():
    return beside("codegraph-router")


def this_machine():
    return value(read_env(os.path.join(memory_dir(), "env")), "DRSG_HOST") or "hub"


def share_graph(args):
    """The token goes from this repository's .mcp.json to the other machine on ssh's
    stdin, so neither a terminal nor an agent's transcript ever holds it."""
    graphs, directory = router(), os.path.realpath(args.dir)
    entry = next((e for e in graphs.load_registry()
                  if not e.get("machine") and os.path.realpath(e["path"]) == directory), None)
    if entry is None:
        return "%s has no code graph here; make one with codegraph.sh install --dir %s" % (directory, directory)
    try:
        url, auth = graphs.endpoint(entry)
    except ValueError as exc:
        return str(exc)
    if not graphs.is_listening(url):
        return "the graph daemon of %s is not running; codegraph.sh start --dir %s" % (directory, directory)
    near = urllib.parse.urlsplit(url).netloc
    address = "%s:%s" % (this_machine(), directory)
    done = subprocess.run(["ssh", "--", args.to, ADD], stdout=subprocess.PIPE, text=True,
                          input=json.dumps({"address": address, "plane": entry["plane"], "auth": auth}))
    if done.returncode or not done.stdout.strip().isdigit():
        return "nothing was shared: %s did not take the graph (ssh exit %d)" % (args.to, done.returncode)
    print("shared %s with %s; its token was sent, not shown" % (address, args.to))
    print("keep this tunnel open here: ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 "
          "-R 127.0.0.1:%s:%s %s" % (done.stdout.strip(), near, args.to))
    return ""


def graph_file(address):
    """Named .mcp.json, as in a repository: the guard keeps agents from reading those."""
    root = os.path.join(os.path.dirname(router().REGISTRY), "remote-graphs")
    return os.path.join(root, hashlib.sha256(address.encode()).hexdigest()[:12], ".mcp.json")


def port_of(entry, graphs):
    return urllib.parse.urlsplit(graphs.endpoint(entry)[0]).port


def free(port):
    with socket.socket() as probe:
        try:
            probe.bind(("127.0.0.1", port))
        except OSError:
            return False
    return True


def add_graph(_args):
    """stdin: what share_graph sent. stdout: the port of the tunnel's end here."""
    try:
        given = json.loads(sys.stdin.read())
        address, plane, auth = given["address"], given["plane"], given["auth"]
        machine = ADDRESS.fullmatch(address).group(1)
        if not re.fullmatch(r"\S+", plane) or not re.fullmatch(r"Bearer [\x21-\x7e]+", auth):
            raise ValueError
    except (ValueError, KeyError, TypeError, AttributeError):
        return "add-graph is run by share-graph on the other machine"
    if machine == this_machine():
        return "%s is on this machine; share-graph is for another one" % address
    graphs = router()
    known = {e["path"]: port_of(e, graphs) for e in graphs.load_remote()}
    start = int(hashlib.sha256(address.encode()).hexdigest(), 16) % len(PORTS)
    port = known.get(address) or next(
        (p for p in (*PORTS[start:], *PORTS[:start]) if p not in known.values() and free(p)), None)
    if port is None:
        return "no free port from %d to %d" % (PORTS[0], PORTS[-1])
    path = graph_file(address)
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    fd, temporary = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".new.")   # mode 0600
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        json.dump({"graph": {"address": address, "plane": plane}, "mcpServers": {"drsg-watch": {
            "type": "http", "url": "http://127.0.0.1:%d/mcp" % port, "headers": {"Authorization": auth}}}}, stream)
    os.replace(temporary, path)
    print(port)
    return ""


def drop_graph(args):
    path = graph_file(args.address)
    if not os.path.exists(path):
        return "%s is not shared with this machine" % args.address
    shutil.rmtree(os.path.dirname(path))
    print("dropped %s; its tunnel can go too" % args.address)
    return ""


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    command = commands.add_parser("join")
    command.add_argument("name")
    command.add_argument("--addr", default="127.0.0.1:7700", help="this machine's end of the tunnel")
    command.add_argument("--again", action="store_true", help="NAME is known: this is that machine, reinstalled")
    command.add_argument("--plain-http", action="store_true", help="allow an address that is not loopback")
    command.set_defaults(run=join)
    commands.add_parser("status").set_defaults(run=status)
    command = commands.add_parser("use")
    command.add_argument("side", choices=("local", "hub"))
    command.add_argument("--reviewer", metavar="DIR", help="with local: the project here whose sessions review")
    command.add_argument("--yes", action="store_true", help="do not ask about Events that stay behind")
    command.set_defaults(run=use)
    command = commands.add_parser("share-graph")
    command.add_argument("dir")
    command.add_argument("--to", required=True, metavar="HOST", help="SSH name of the machine that will ask")
    command.set_defaults(run=share_graph)
    commands.add_parser("add-graph").set_defaults(run=add_graph)
    command = commands.add_parser("drop-graph")
    command.add_argument("address", metavar="NAME:/path")
    command.set_defaults(run=drop_graph)
    args = parser.parse_args()
    problem = args.run(args)
    if problem:
        print("ERROR: " + problem, file=sys.stderr)
    return 1 if problem else 0


if __name__ == "__main__":
    sys.exit(main())
