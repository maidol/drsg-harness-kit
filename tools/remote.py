#!/usr/bin/env python3
"""Use the memory daemon of another machine, so that projects here and there can
send each other Events. Run it on the machine WITHOUT the daemon, behind an SSH
tunnel (README, "Reviewer and executor on two machines").

  remote.py join NAME [--addr HOST:PORT]   the daemon's token comes on stdin
  remote.py status                         is the daemon reachable, which projects are here

NAME is this machine's name in the graph: its projects are stored as NAME:/path.
"""
import argparse
import getpass
import ipaddress
import os
import re
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import drsg_rpc
import project_registry

NAME = re.compile(r"[a-z0-9][a-z0-9._-]*")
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
    print("next: ./setup.sh --project DIR [--codex] [--dsh]")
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
    args = parser.parse_args()
    problem = args.run(args)
    if problem:
        print("ERROR: " + problem, file=sys.stderr)
    return 1 if problem else 0


if __name__ == "__main__":
    sys.exit(main())
