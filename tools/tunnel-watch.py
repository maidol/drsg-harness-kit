#!/usr/bin/env python3
"""Keep the SSH tunnels between two machines working (README, "Tunnels that repair
themselves"). systemd starts a tunnel again when ssh exits; it cannot see a tunnel
whose ssh runs and carries nothing. This sends a request through each one, and
restarts those that do not carry it.

On the machine that opens the tunnels:
  tunnel-watch.py check       ask through every tunnel once; changes nothing
  tunnel-watch.py install     keep doing it, as a systemd user service
  tunnel-watch.py uninstall   stop and remove that service
(`run` is what the service runs.)

A tunnel is a systemd user service named drsg-*tunnel*.service that runs ssh with
-L or -R. One that was stopped by hand stays stopped.
"""
import argparse
import getopt
import os
import re
import select
import socket
import subprocess
import sys
import time

UNITS = "drsg-*tunnel*.service"
SERVICE = "drsg-keep-tunnels.service"
SSH_OPTIONS = "1246ab:c:e:fgi:kl:m:no:p:qstvxAB:CD:E:F:GI:J:KL:MNO:P:Q:R:S:TVw:W:XYy"
KEEP = ("-4", "-6", "-b", "-c", "-F", "-i", "-I", "-J", "-l", "-m", "-o", "-p")
ASK_WITH = ("BatchMode=yes", "ConnectTimeout=10", "ControlMaster=no", "ControlPath=none", "LogLevel=ERROR")
FORWARD = re.compile(r"(?:(\[[^\]]*\]|[^:\[\]]*):)?(\d+):(?:\[[^\]]+\]|[^:]+):\d+")
REQUEST = b"GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
EVERY, AGAIN = 60, 10       # seconds between rounds; after a first failure
YOUNG = 30                  # a tunnel this fresh may still be logging in
FAILURES = 2                # in a row, before a restart
PAUSE, LONGEST = 60, 300    # after a restart; doubles while restarting does not help
PATIENCE = 10               # for an answer
LOGIN = 15                  # more, when the question needs an SSH login first

OK, BROKEN, BEHIND, UNKNOWN = "ok", "broken", "behind", "unknown"


# ---- which tunnels ------------------------------------------------------------
def systemctl(*args):
    done = subprocess.run(["systemctl", "--user", *args], stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True)
    if done.returncode:
        raise RuntimeError("systemctl --user %s: %s" % (args[0], done.stderr.strip() or "exit %d" % done.returncode))
    return done.stdout


def parse(command):
    """(forwards, ssh command to ask with, SSH name) of a tunnel's command line."""
    words = command.split()
    options, rest = getopt.gnu_getopt(words[1:], SSH_OPTIONS)
    forwards = []
    for flag, given in options:
        match = FORWARD.fullmatch(given) if flag in ("-L", "-R") else None
        if match:
            host = (match.group(1) or "").strip("[]")
            forwards.append((flag, "127.0.0.1" if host in ("", "*", "localhost") else host,
                             int(match.group(2))))
    ask = [words[0]]
    for option in ASK_WITH:
        ask += ["-o", option]
    for flag, given in options:
        if flag in KEEP:
            ask += [flag, given] if given else [flag]
    return forwards, ask, rest[0] if rest else ""


def tunnels():
    """[(unit, its state, seconds since it started, forwards, ask, SSH name)]"""
    found = []
    listed = systemctl("list-unit-files", UNITS, "--no-legend", "--plain")
    for unit in sorted(line.split()[0] for line in listed.splitlines() if line.strip()):
        shown = dict(line.split("=", 1) for line in systemctl(
            "show", unit, "-p", "ActiveState", "-p", "ExecStart",
            "-p", "ActiveEnterTimestampMonotonic").splitlines() if "=" in line)
        command = re.search(r"argv\[\]=(.*?) ; ", shown.get("ExecStart", ""))
        try:
            forwards, ask, name = parse(command.group(1)) if command else ([], [], "")
        except getopt.GetoptError:
            continue
        if forwards and name:
            started = int(shown.get("ActiveEnterTimestampMonotonic") or 0) / 1e6
            found.append((unit, shown.get("ActiveState", ""), time.monotonic() - started, forwards, ask, name))
    return found


# ---- one question -------------------------------------------------------------
def ask_here(host, port):
    """Through -L: this end is a port of this machine."""
    try:
        with socket.create_connection((host, port), PATIENCE) as near:
            near.settimeout(PATIENCE)
            near.sendall(REQUEST)
            answer = near.recv(64)
    except socket.timeout:
        return BROKEN, "no answer through port %d" % port
    except ConnectionRefusedError:
        return BROKEN, "nothing listens on port %d here" % port
    except OSError:
        answer = b""
    # ssh hangs up at once when it reached the other machine and found no server there
    return (OK, "") if answer else (BEHIND, "no server behind port %d on the other machine" % port)


def ask_there(ask, name, host, port):
    """Through -R: that end is a port of the other machine, so go there and come back."""
    there = "[%s]:%d" % (host, port) if ":" in host else "%s:%d" % (host, port)
    problem = b""
    with subprocess.Popen([*ask, "-W", there, name], bufsize=0, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as ssh:
        try:
            ssh.stdin.write(REQUEST)      # stays open: a server may drop a request that ends early
        except BrokenPipeError:
            pass
        ready, _, _ = select.select([ssh.stdout], [], [], LOGIN + PATIENCE)
        answer = os.read(ssh.stdout.fileno(), 64) if ready else None
        if answer == b"":                 # ssh is ending; it says why
            try:
                ssh.wait(PATIENCE)
                problem = ssh.stderr.read()
            except subprocess.TimeoutExpired:
                pass
        ssh.kill()
    if answer is None:
        return BROKEN, "no answer through port %d there" % port
    if answer:
        return OK, ""
    if b"prohibited" in problem:
        return UNKNOWN, "the other machine does not let this one ask"
    if b"stdio forwarding failed" in problem:
        return BROKEN, "nothing listens on port %d there" % port
    if ssh.returncode == 255:
        return UNKNOWN, "cannot log in to the other machine"
    return BEHIND, "no server behind port %d on this machine" % port


def examine(forwards, ask, name):
    """The worst answer of a tunnel's forwards."""
    answers = [ask_here(host, port) if flag == "-L" else ask_there(ask, name, host, port)
               for flag, host, port in forwards]
    return min(answers, key=lambda answer: (BROKEN, UNKNOWN, BEHIND, OK).index(answer[0]))


# ---- the service --------------------------------------------------------------
class Watch:
    def __init__(self):
        self.failures, self.restarts, self.not_before, self.said = {}, {}, {}, {}

    def say(self, unit, text):
        if self.said.get(unit, "works") != text:
            print("%s: %s" % (unit, text), flush=True)
        self.said[unit] = text

    def restart(self, unit, why):
        tried = self.restarts.get(unit, 0)
        self.restarts[unit], self.failures[unit] = tried + 1, 0
        self.not_before[unit] = time.monotonic() + min(PAUSE * 2 ** tried, LONGEST)
        self.said[unit] = "restarted"
        print("%s: %s; restarting it" % (unit, why), flush=True)
        systemctl("restart", "--no-block", unit)

    def round(self):
        """Look at every tunnel once. True when one failed and has to be asked again soon."""
        soon = False
        for unit, state, age, forwards, ask, name in tunnels():
            if state == "failed":           # systemd gave up on it
                answer, why = BROKEN, "systemd gave up on it"
                self.failures[unit] = FAILURES
            elif state != "active" or age < YOUNG:
                self.failures[unit] = 0     # systemd is starting it, or it was stopped by hand
                continue
            else:
                answer, why = examine(forwards, ask, name)
            if answer == OK:
                self.failures[unit] = self.restarts[unit] = 0
                self.say(unit, "works")
            elif answer != BROKEN:          # a restart would not change this
                self.failures[unit] = 0
                self.say(unit, why)
            else:
                if state != "failed":
                    self.failures[unit] = self.failures.get(unit, 0) + 1
                if self.failures[unit] < FAILURES:
                    soon = True
                elif time.monotonic() >= self.not_before.get(unit, 0):
                    self.restart(unit, why)
        return soon


def run(_args):
    watch = Watch()
    while True:
        try:
            soon = watch.round()
        except (RuntimeError, OSError) as exc:
            print("ERROR: %s" % exc, flush=True)
            soon = False
        time.sleep(AGAIN if soon else EVERY)


# ---- commands -----------------------------------------------------------------
def none_found():
    return "no tunnel here: no systemd user service %s runs ssh with -L or -R" % UNITS


def check(_args):
    found, bad = tunnels(), 0
    for unit, state, _age, forwards, ask, name in found:
        if state == "active":
            answer, why = examine(forwards, ask, name)
        else:
            answer, why = state, "systemd says %s" % state
        bad += answer != OK
        print("%s: %s" % (unit, "works" if answer == OK else why))
    if not found:
        return none_found()
    return "%d of %d tunnels do not work" % (bad, len(found)) if bad else ""


def unit_file():
    config = os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config")
    return os.path.join(config, "systemd", "user", SERVICE)


def install(_args):
    found = tunnels()
    if not found:
        return none_found()
    script = os.path.abspath(__file__).replace("%", "%%")
    os.makedirs(os.path.dirname(unit_file()), exist_ok=True)
    with open(unit_file(), "w", encoding="utf-8") as stream:
        stream.write("[Unit]\nDescription=Restart SSH tunnels that carry nothing\n"
                     "[Service]\nExecStart=/usr/bin/env python3 \"%s\" run\nRestart=always\nRestartSec=10\n"
                     "[Install]\nWantedBy=default.target\n" % script)
    systemctl("daemon-reload")
    systemctl("enable", SERVICE)
    systemctl("restart", SERVICE)       # also when it ran already: it may be an older version
    print("watching %d tunnel(s): %s" % (len(found), ", ".join(unit for unit, *_ in found)))
    print("log: journalctl --user -u %s" % SERVICE.removesuffix(".service"))
    return ""


def uninstall(_args):
    if not os.path.exists(unit_file()):
        return "%s is not installed" % SERVICE
    systemctl("disable", "--now", SERVICE)
    os.remove(unit_file())
    systemctl("daemon-reload")
    print("removed %s; the tunnels keep running" % SERVICE)
    return ""


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    for command in (check, install, uninstall, run):
        commands.add_parser(command.__name__).set_defaults(run=command)
    args = parser.parse_args()
    try:
        problem = args.run(args)
    except (RuntimeError, OSError) as exc:
        problem = str(exc)
    except KeyboardInterrupt:
        problem = ""
    if problem:
        print("ERROR: " + problem, file=sys.stderr)
    return 1 if problem else 0


if __name__ == "__main__":
    sys.exit(main())
