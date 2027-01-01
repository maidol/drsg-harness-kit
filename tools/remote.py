#!/usr/bin/env python3
"""Two machines, one memory daemon, so that projects here and there can send each
other Events (README, "Reviewer and executor on two machines").

On the machine WITHOUT the daemon, behind an SSH tunnel:
  remote.py join NAME [--addr HOST:PORT]   the daemon's token comes on stdin
  remote.py status                         is the daemon reachable, which projects are here
NAME is this machine's name in the graph: its projects are stored as NAME:/path.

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
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import drsg_rpc
import project_registry

NAME = re.compile(r"[a-z0-9][a-z0-9._-]*")
ADDRESS = re.compile(r"([a-z0-9][a-z0-9._-]*):(/[^\x00-\x1f]*)")
PORTS = range(20000, 30000)     # below the range outgoing connections take theirs from
ADD = "python3 ~/.drsg-memory/tools/remote.py add-graph"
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
    fd, temporary = tempfile.mkstemp(dir=memory_dir(), prefix=".env.")   # mode 0600
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        stream.write("\n".join(["%s=%s" % pair for pair in values] + kept) + "\n")
    os.replace(temporary, env)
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
    print("machine %s, daemon %s: ok" % (name, api))
    for path in sorted(path for path in found if project_registry.local_path(path, name)):
        print("  " + path)
    return ""


# ---- code graphs --------------------------------------------------------------
def router():
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "codegraph-router.py")
    spec = importlib.util.spec_from_file_location("codegraph_router", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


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
