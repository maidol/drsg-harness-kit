#!/usr/bin/env python3
"""Files that travel with an Event, for a recipient on another machine.

An Event's `ref` names a path, which is worth nothing on a machine that does not
have it. Documents are stored as `EventFile` nodes next to the Event; a candidate
(an uncommitted tree for review) as one node with a Git pack of the objects the
other side lacks. A pack needs no trust: a tree is named by its content, so what
arrives is the tree that was announced or it is refused. From a repository that has
to stay on its machine only the diff goes: there the reader trusts the tools that
made it, and commit_auth_apply computes the tree again before it commits.

Everything here is deleted when the Event is closed. `rpc` is that of event.py.
"""
import base64
import hashlib
import os
import re
import subprocess
import tempfile

LABEL = "EventFile"
MAX_FILES = 20
MAX_TEXT = 1 << 20      # bytes of one document
MAX_PACK = 16 << 20     # bytes of a candidate's pack; the daemon takes 64 MiB a call
TIMEOUT = 60            # seconds, for a call that carries a file
PATH = re.compile(r"[^\s，。；、：（）()`'\"<>]+")


# ---- documents --------------------------------------------------------------
def named_in(ref, project):
    """Files of this project that `ref` names, absolute or relative to it."""
    found = []
    for word in PATH.findall(ref or ""):
        path = os.path.realpath(os.path.join(project, word))
        if "/" in word and path.startswith(project + os.sep) and os.path.isfile(path) and path not in found:
            found.append(path)
    return found


def documents(check_secrets, project, given, sensitive):
    """[(path in the project, text)] of the files and directories in `given`.
    `sensitive` is category() of the sensitive-file guard."""
    project, paths = os.path.realpath(project), []
    for path in given:
        path = os.path.join(project, path)
        if os.path.isdir(path):
            for base, folders, names in os.walk(path):
                folders.sort()
                paths += [os.path.join(base, name) for name in sorted(names)]
        else:
            paths.append(path)
    if len(paths) > MAX_FILES:
        raise ValueError("%d files to attach, at most %d" % (len(paths), MAX_FILES))
    out = {}
    for path in paths:
        real = os.path.realpath(path)
        if not real.startswith(project + os.sep):
            raise ValueError("%s is outside this project and is not attached" % path)
        name = os.path.relpath(real, project)
        if sensitive(real) or sensitive(path):
            raise ValueError("%s may hold credentials and is not attached" % name)
        if not os.path.isfile(real):
            raise ValueError("%s is not a file" % path)
        with open(real, "rb") as stream:
            data = stream.read(MAX_TEXT + 1)
        if len(data) > MAX_TEXT:
            raise ValueError("%s is larger than %d bytes" % (name, MAX_TEXT))
        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError:
            raise ValueError("%s is not a UTF-8 text file" % name) from None
        try:
            check_secrets(text, "")
        except ValueError as exc:
            raise ValueError("%s: %s" % (name, exc)) from None
        if out.setdefault(name, text) is not text:
            raise ValueError("two attached files are called %s" % name)
    return list(out.items())


# ---- candidates -------------------------------------------------------------
def git(repo, args, data=None):
    env = {name: value for name, value in os.environ.items() if not name.startswith("GIT_")}
    done = subprocess.run(["git", "-C", repo] + args, input=data, env=env, capture_output=True)
    if done.returncode:
        raise ValueError("git %s failed: %s" % (args[0], done.stderr.decode("utf-8", "replace").strip()[:400]))
    return done.stdout


def pack(repo, tree, parent):
    """What a clone of the same remote lacks of `tree` and `parent`."""
    known = git(repo, ["for-each-ref", "--format=^%(objectname)", "refs/remotes"])
    data = git(repo, ["pack-objects", "--revs", "--stdout", "-q"], ("%s\n%s\n" % (tree, parent)).encode() + known)
    if len(data) > MAX_PACK:
        raise ValueError("the candidate is %d MiB with the commits no remote has, at most %d; the user has to "
                         "push the parent commit first" % (len(data) >> 20, MAX_PACK >> 20))
    return data


def stays_here(repo):
    """Whether only a diff may leave `repo`: nobody can have a clone when it has no
    remote (a pack would be its whole history), or its owner says so."""
    done = subprocess.run(["git", "-C", repo, "config", "--get", "drsg.candidate"], capture_output=True, text=True)
    said = done.stdout.strip()
    if said not in ("", "diff"):
        raise ValueError("git config drsg.candidate is %s; it can only be diff" % said)
    return bool(said) or not git(repo, ["for-each-ref", "--count=1", "refs/remotes"])


def diff(redact, repo, tree, parent):
    """(diff to read, kinds of secrets masked in it). Its new lines passed
    refuse_secrets(); the old ones around them are masked instead, line by line, so
    no new line is hidden from the reader. A secret of several lines cannot be masked
    that way, and the context can cut it: ValueError for a file that has one."""
    options = ["-r", "-p", "--no-renames", "--no-color", "--no-ext-diff", "--no-textconv", parent, tree]
    whole = git(repo, ["diff-tree", "-U%d" % MAX_PACK] + options).decode("utf-8", "replace")
    for part in re.split(r"(?m)^(?=diff --)", whole):
        head, _, body = part.partition("\n")
        for side in (" ", "-"), (" ", "+"):
            lines = [line[1:] for line in body.split("\n") if line.startswith(side)]
            if redact("\n".join(lines))[0] != "\n".join(redact(line)[0] for line in lines):
                raise ValueError("%s has a secret that runs over several lines, and a diff can show a part of it that "
                                 "is not recognized; leave this file out, the user has to commit it"
                                 % re.sub(r"^diff --git .* b/", "", head))
    data = git(repo, ["diff-tree", "--stat", "-U10"] + options)
    if len(data) > MAX_PACK:
        raise ValueError("the diff is %d MiB, at most %d" % (len(data) >> 20, MAX_PACK >> 20))
    lines = [re.sub(r"^(@@ .*? @@).*", r"\1", line) for line in data.decode("utf-8", "replace").split("\n")]
    masked = [redact(line) for line in lines]       # what git puts after @@ is a line from further up, cut short
    return "\n".join(text for text, _ in masked), sorted({kind for _, kinds in masked for kind in kinds})


def refuse_secrets(check_secrets, repo, tree, parent, sensitive, below=True):
    """ValueError when what is sent may hold credentials: in the files the candidate
    changes, or, with `below`, in the commits under it that no remote has, which a
    pack takes along. Lines that were there before are not looked at."""
    unpushed = [parent, "--not", "--remotes"] if below else ["--max-count=0", parent]
    options = ["--no-renames", "--diff-filter=d"]
    names = (git(repo, ["diff-tree", "-r", "-z", "--name-only"] + options + [parent, tree])
             + git(repo, ["log", "-z", "--format=", "--name-only", "--cc"] + options + unpushed))
    for name in names.split(b"\0"):
        name = os.fsdecode(name.strip(b"\n"))
        if name and sensitive(os.path.join(repo, name)):
            raise ValueError("%s may hold credentials and is not sent" % name)
    options += ["-p", "-U0", "--text", "--no-color", "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/"]
    patch = (git(repo, ["diff-tree", "-r"] + options + [parent, tree])
             + git(repo, ["-c", "log.showRoot=true", "log", "--format=", "--cc"] + options + unpushed))
    parts = [("the message of a commit that no remote has", git(repo, ["log", "--format=%B"] + unpushed))]
    for part in re.split(rb"(?m)^(?=diff --)", patch):
        head, _, body = part.partition(b"\n")
        name = re.sub(r"^diff --(git .* b/|cc )", "", head.decode("utf-8", "replace"))
        parts.append((name, b"\n".join(line[1:] for line in body.split(b"\n") if line.startswith(b"+"))))
    for name, data in parts:
        try:
            check_secrets(data.decode("utf-8", "replace"), "")
        except ValueError as exc:
            raise ValueError("%s: %s" % (name, exc)) from None


def changed(repo, parent, tree):
    """Paths that differ; ValueError when `repo` does not hold both."""
    for name, kind in ((parent, "commit"), (tree, "tree")):
        if git(repo, ["cat-file", "-t", name]).decode().strip() != kind:
            raise ValueError("%s is not a %s in %s" % (name, kind, repo))
    names = git(repo, ["diff-tree", "-r", "--no-renames", "--name-only", "-z", parent, tree])
    return sorted(os.fsdecode(name) for name in names.split(b"\0") if name)


def unpack(repo, candidate):
    """Bring a candidate's objects into `repo`; no ref, index or file of it changes."""
    try:
        git(repo, ["-c", "transfer.fsckObjects=true", "unpack-objects", "-q", "--strict"], candidate["pack"])
    except ValueError as exc:
        raise ValueError("%s has not all the commits this candidate builds on; run git fetch there, then "
                         "try again (%s)" % (repo, exc)) from None
    if changed(repo, candidate["parent"], candidate["tree"]) != sorted(candidate["files"]):
        raise ValueError("the candidate changes other files than it lists; do not accept it")


# ---- in the graph -----------------------------------------------------------
def store(rpc, plane, key, docs, candidate, token):
    rows = [{"name": name, "sha256": hashlib.sha256(text.encode()).hexdigest(), "text": text} for name, text in docs]
    if candidate:
        row = dict(candidate)
        if "diff" in row:
            data = row.pop("diff").encode()
            row.update(name="candidate.diff", text=data.decode())
        else:
            data = row["pack"]
            row.update(name="candidate.pack", pack=base64.b64encode(data).decode())
        rows.append(dict(row, sha256=hashlib.sha256(data).hexdigest()))
    for number, row in enumerate(rows):
        node = "%s/file/%d" % (key, number)
        rpc("node.create", {"plane": plane, "key": node, "labels": [LABEL], "properties": dict(row, event=key)}, token, TIMEOUT)
        rpc("edge.create", {"plane": plane, "src": key, "dst": node, "type": "ATTACHED"}, token)


def load(rpc, plane, key, token):
    """(documents, candidate or None), each checked against its sha256."""
    res = rpc("plane.cypher", {"plane": plane, "params": {"key": key},
                                   "query": "MATCH (f:%s) WHERE f.event = $key RETURN f" % LABEL}, token, TIMEOUT)
    docs, candidate = [], None
    for row in (node.get("properties") or {} for node in res.get("nodes", [])):
        data = base64.b64decode(row["pack"]) if "pack" in row else row["text"].encode()
        if hashlib.sha256(data).hexdigest() != row["sha256"]:
            raise ValueError("%s arrived damaged" % row["name"])
        if "tree" in row:
            candidate = dict(row, **{"pack" if "pack" in row else "diff": data})
        else:
            docs.append((row["name"], data))
    return sorted(docs), candidate


def remove(rpc, plane, key, token):
    res = rpc("plane.cypher", {"plane": plane, "params": {"key": key},
                                   "query": "MATCH (f:%s) WHERE f.event = $key RETURN key(f)" % LABEL}, token)
    for row in res.get("rows", []):
        rpc("node.delete", {"plane": plane, "key": row[0]}, token)


def save(project, key, docs):
    """Write the documents to .drsg/inbox/KEY of the receiving project: [(name, path)]."""
    if not re.fullmatch(r"[A-Za-z0-9._@-]+", key):
        raise ValueError("unexpected Event key")
    root = os.path.join(os.path.realpath(project), ".drsg", "inbox", key)
    out = []
    for name, data in docs:
        if name.startswith("/") or "\0" in name or os.path.normpath(name) != name or name.split("/")[0] in ("", ".", ".."):
            raise ValueError("unexpected file name %r" % name)
        path = os.path.join(root, name)
        os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
        if os.path.realpath(path) != path:
            raise ValueError("%s leads out of the inbox" % name)
        fd, temporary = tempfile.mkstemp(dir=os.path.dirname(path))
        with os.fdopen(fd, "wb") as stream:
            stream.write(data)
        os.replace(temporary, path)
        out.append((name, path))
    return out
