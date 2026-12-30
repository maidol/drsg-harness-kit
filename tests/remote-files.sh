#!/usr/bin/env bash
# Files that travel with an Event between two machines: a plan goes out, an
# uncommitted candidate comes back, and the reviewer authorizes its commit
# without seeing the other machine's disk. Same set-up as remote-projects.sh.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
BIN="${DRSG_MEM_BIN:-$HOME/.drsg-memory/bin/drsg}"
[ -x "$BIN" ] || BIN="$(command -v drsg || true)"
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  echo "SKIP remote-files: no drsg binary (set DRSG_MEM_BIN)"
  exit 0
fi
T="$(mktemp -d)"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
DRSG_TOKEN=fake-token "$BIN" --db "$T/memory.drsg" serve --addr "127.0.0.1:$PORT" >"$T/daemon.log" 2>&1 &
DAEMON=$!
trap 'kill "$DAEMON" 2>/dev/null; wait "$DAEMON" 2>/dev/null; rm -rf "$T"' EXIT
for _ in $(seq 1 50); do
  curl -sf -m 1 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break
  sleep 0.2
done
REPO="$REPO" T="$T" PORT="$PORT" python3 - <<'PY'
import json, os, re, subprocess, sys, urllib.request
repo, T, port = os.environ["REPO"], os.path.realpath(os.environ["T"]), os.environ["PORT"]
api = "http://127.0.0.1:%s/rpc" % port
passed = failed = 0


def check(name, got, want):
    global passed, failed
    if got == want:
        passed += 1
        print("ok   " + name)
    else:
        failed += 1
        print("FAIL %s\n     got  %r\n     want %r" % (name, got, want))


def rpc(method, **params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    request = urllib.request.Request(api, data=body, headers={
        "Content-Type": "application/json", "Authorization": "Bearer fake-token"})
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=5) as r:
        out = json.load(r)
    if "error" in out:
        raise RuntimeError(out["error"])
    return out["result"]


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def read(path):
    with open(path) as f:
        return f.read()


def git(where, *args):
    clean = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    clean.update(HOME=T, GIT_CONFIG_NOSYSTEM="1")
    done = subprocess.run(["git", "-C", where, *args], capture_output=True, text=True, env=clean)
    return done.stdout.strip() if done.returncode == 0 else "git failed: " + done.stderr.strip()


def env(machine, project):
    out = {k: v for k, v in os.environ.items() if not k.startswith(("DRSG_", "CLAUDE", "EVENT_POLL", "GIT_"))}
    out.update(HOME=T + "/home-" + (machine or "hub"), CLAUDE_PROJECT_DIR=project,
               EVENT_POLL_OWNER_PID="0", GIT_CONFIG_NOSYSTEM="1")
    if machine:
        out["DRSG_HOST"] = machine
    return out


def tool(machine, project, name, /, **args):
    call = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": args}}
    done = subprocess.run([sys.executable, repo + "/tools/mcp_events.py", project], text=True,
                          input=json.dumps(call) + "\n", capture_output=True, env=env(machine, project), timeout=60)
    result = json.loads(done.stdout)["result"]
    return result["content"][0]["text"], result["isError"]


def action(answer):
    """What a refused post tells the model to do."""
    if not answer[1]:
        return "sent"
    if '"errors"' not in answer[0]:
        return answer[0]
    return json.loads(answer[0].split(" ", 1)[1])["errors"][0]["action"]


def key_of(answer):
    assert not answer[1], answer
    return re.search(r"evt-\S+", answer[0]).group()


def event(key):
    return rpc("node.get", plane="memory", key=key)["properties"]


def stored(key):
    return rpc("plane.cypher", plane="memory", params={"key": key},
               query="MATCH (f:EventFile) WHERE f.event = $key RETURN f.name")["rows"]


def events():
    return len(rpc("plane.cypher", plane="memory", params={}, query="MATCH (e:Event) RETURN key(e)")["rows"])


# The reviewer sits next to the daemon and has a clone; the executor is on `box`.
for home in ("", "/home-hub", "/home-box"):
    write(T + home + "/.gitconfig", "[user]\n\tname = Example\n\temail = dev@example.com\n[init]\n\tdefaultBranch = main\n")
reviewer, clone, app, other = T + "/hub/reviewer", T + "/hub/clone", T + "/box/app", T + "/hub/other"
write(T + "/seed/a.txt", "one\n")
write(T + "/seed/.gitignore", ".drsg/\n*.log\n")
git(T + "/seed", "init", "-q")
git(T + "/seed", "add", "-A")
git(T + "/seed", "commit", "-qm", "first")
git(T, "clone", "-q", "--bare", T + "/seed", T + "/up.git")
for where in (clone, app):
    git(T, "clone", "-q", T + "/up.git", where)
rpc("plane.create", name="memory")
for name, path, address in (("reviewer", reviewer, reviewer), ("other", other, other), ("app", app, "box:" + app)):
    write(path + "/.drsg/env", "DRSG_TOKEN=fake-token\nDRSG_API=%s\nDRSG_PLANE=memory\n" % api)
    rpc("node.create", plane="memory", key=name, labels=["Project"], properties={"path": address})
for machine in ("hub", "box"):
    write(T + "/home-%s/.drsg-memory/commit-auth.json" % machine, json.dumps({"reviewer": reviewer}))

# 1. A plan named in `ref` goes along by itself, but only to another machine.
write(reviewer + "/plans/p1/plan.md", "do this\n")
write(reviewer + "/plans/p1/more/patch.diff", "+x\n")
near = tool("", reviewer, "event_post", recipient=other, summary="s", ref="plans/p1/plan.md")
check("a recipient on this machine gets the path only", event(key_of(near))["ref"], "plans/p1/plan.md")
plan = key_of(tool("", reviewer, "event_post", recipient="box:" + app, summary="A: plan",
                   ref=reviewer + "/plans/p1/plan.md", attach=["plans/p1/more"]))
check("the reader is told how to get them", event(plan)["ref"],
      reviewer + "/plans/p1/plan.md（附件 2 个，先调用 event_fetch 取到本机）")
got = tool("box", app, "event_fetch", event_key=plan)
inbox = app + "/.drsg/inbox/" + plan
check("fetched", got, ("2 document(s), <path at the sender> -> <path here>:\n"
                       "  plans/p1/more/patch.diff -> %s/plans/p1/more/patch.diff\n"
                       "  plans/p1/plan.md -> %s/plans/p1/plan.md" % (inbox, inbox), False))
check("the contents arrived", [read(inbox + "/plans/p1/" + n) for n in ("plan.md", "more/patch.diff")], ["do this\n", "+x\n"])
check("only the user can read them", oct(os.stat(inbox + "/plans/p1/plan.md").st_mode & 0o777), "0o600")
check("Git does not see the inbox", git(app, "status", "--porcelain"), "")
check("another project cannot fetch them", tool("", other, "event_fetch", event_key=plan),
      ("ValueError: no Event of this project has that key", True))

# 2. What is not sent. Nothing is posted then.
before = events()
write(reviewer + "/plans/.env", "A=1\n")
write(reviewer + "/plans/key.md", "token: ghp_" + "a1B2" * 9 + "\n")
write(T + "/hub/outside.md", "x")
os.symlink(T + "/hub/outside.md", reviewer + "/plans/link.md")
with open(reviewer + "/plans/pic.png", "wb") as f:
    f.write(b"\x89PNG\xff")
write(reviewer + "/plans/long.md", "x" * ((1 << 20) + 1))
for number in range(21):
    write(reviewer + "/plans/many/%d.md" % number, "x")
for name, path, want in (
        ("a file over 1 MiB", "plans/long.md", "plans/long.md is larger than 1048576 bytes"),
        ("more than 20 files", "plans/many", "21 files to attach, at most 20"),
        ("a credential file", "plans/.env", "plans/.env may hold credentials and is not attached"),
        ("a binary file", "plans/pic.png", "plans/pic.png is not a UTF-8 text file"),
        ("a file of somebody else", T + "/hub/outside.md", T + "/hub/outside.md is outside this project and is not attached"),
        ("a link to one", "plans/link.md", reviewer + "/plans/link.md is outside this project and is not attached"),
        ("a missing file", "plans/none.md", reviewer + "/plans/none.md is not a file")):
    check(name, action(tool("", reviewer, "event_post", recipient="box:" + app, summary="s", attach=[path])), want)
refused = action(tool("", reviewer, "event_post", recipient="box:" + app, summary="s", attach=["plans/key.md"]))
check("a file with a token in it, which is not repeated", (refused.startswith("plans/key.md: "), "ghp_" in refused), (True, False))
check("nothing was posted", events(), before)

# 2b. Nor in a candidate, in what it changes or in a commit below it that no remote has.
KEY = "ghp_" + "a1B2" * 9
base = git(app, "rev-parse", "HEAD")


def offered(*paths, force=()):
    text, bad = tool("box", app, "event_reply", event_key=plan, summary="s",
                     candidate={"files": list(paths), "force_paths": list(force)})
    return action((text, bad)), KEY in text


SECRET = "%s: refused: summary/ref looks like it carries a secret (github-token). Write the variable name or <hidden> instead of the value."
before = events()
write(app + "/.env", "A=1\n")
check("a credential file in a candidate", offered(".env"), (".env may hold credentials and is not sent", False))
write(app + "/keys.log", KEY + "\n")
check("a token in a new file, ignored or not", offered("keys.log", force=["keys.log"]), (SECRET % "keys.log", False))
with open(app + "/data.bin", "wb") as f:
    f.write(b"\0\xff\n" + KEY.encode() + b"\n")
check("a token in a binary file", offered("data.bin"), (SECRET % "data.bin", False))
write(app + "/b.txt", "b\n")
git(app, "add", "-f", "keys.log")
git(app, "commit", "-qm", "a key")
git(app, "rm", "-q", "keys.log")
git(app, "commit", "-qm", "no key")
check("a token that an unpushed commit still has", offered("b.txt"), (SECRET % "keys.log", False))
git(app, "reset", "-q", "--hard", base)
write(app + "/b.txt", "b\n")
git(app, "commit", "-q", "--allow-empty", "-m", "uses " + KEY)
check("a token in the message of one", offered("b.txt"), (SECRET % "the message of a commit that no remote has", False))
git(app, "reset", "-q", "--hard", base)
check("nothing was posted for any", events(), before)
write(T + "/seed/old.txt", (KEY + "\n") * 2 + "old\n")
git(T + "/seed", "add", "-A")
git(T + "/seed", "commit", "-qm", "the remote has a key")
git(T + "/seed", "push", "-q", T + "/up.git", "HEAD:main")
for where in (clone, app):
    git(where, "pull", "-q")
write(app + "/old.txt", KEY + "\nnew\n")
check("what the remote already has is no reason", offered("old.txt"), ("sent", False))
git(app, "checkout", "-q", "old.txt")
os.remove(app + "/.env")
os.remove(app + "/data.bin")
os.remove(app + "/b.txt")

# 3. The candidate: one unpushed commit below it, an ignored file, nothing staged.
write(app + "/a.txt", "one\ntwo\n")
git(app, "commit", "-qam", "not pushed")
write(app + "/a.txt", "one\ntwo\nthree\n")
write(app + "/new.txt", "new\n")
write(app + "/keep.log", "kept\n")
write(app + "/unrelated.txt", "not listed\n")
files = ["a.txt", "keep.log", "new.txt"]
check("an ignored file has to be named", "keep.log" in action(tool(
    "box", app, "event_reply", event_key=plan, summary="s", candidate={"files": files})), True)
check("a file without a change is refused", action(tool(
    "box", app, "event_reply", event_key=plan, summary="s", candidate={"files": ["a.txt", ".gitignore"]})),
    "files has paths that do not differ from HEAD")
receipt = key_of(tool("box", app, "event_reply", event_key=plan, summary="done, please review", kind="handoff",
                      candidate={"files": files, "force_paths": ["keep.log"]}))
check("nothing was staged for it", git(app, "diff", "--cached", "--name-only"), "")
parent = git(app, "rev-parse", "HEAD")
tree = re.search(r"候选 tree ([0-9a-f]{40})", event(receipt)["ref"]).group(1)
told = tool("", reviewer, "event_fetch", event_key=receipt)[0].splitlines()
check("without a clone it says what to pass", (told[0], told[-1]), ("candidate: tree " + tree,
      "  not unpacked: call event_fetch again with repo=<a clone of that repository here>"))
state = [git(clone, "status", "--porcelain"), git(clone, "for-each-ref"), git(clone, "rev-parse", "HEAD")]
check("the tree is not in the clone yet", git(clone, "cat-file", "-t", tree).startswith("git failed"), True)
git(T, "init", "-q", T + "/hub/empty")
check("a repository without the base says to fetch",
      "has not all the commits this candidate builds on; run git fetch there"
      in tool("", reviewer, "event_fetch", event_key=receipt, repo=T + "/hub/empty")[0], True)
rpc("node.update", plane="memory", key=receipt + "/file/0", set={"files": files[:2]})
check("a list that hides a changed file", tool("", reviewer, "event_fetch", event_key=receipt, repo=clone),
      ("ValueError: the candidate changes other files than it lists; do not accept it", True))
rpc("node.update", plane="memory", key=receipt + "/file/0", set={"files": files})
told = tool("", reviewer, "event_fetch", event_key=receipt, repo=clone)
check("unpacked", (told[0].splitlines()[-2], told[1]), ("  read:  git -C %s diff %s %s" % (clone, parent, tree), False))
check("the clone's files, branches and HEAD are as before",
      [git(clone, "status", "--porcelain"), git(clone, "for-each-ref"), git(clone, "rev-parse", "HEAD")], state)
check("the diff is the change", git(clone, "diff", "--stat=60", parent, tree).splitlines()[-1].strip(),
      "3 files changed, 3 insertions(+)")

# 4. Authorizing: against the clone's objects, never against a path of the other machine.
order = dict(recipient="box:" + app, tree=tree, parent=parent, target_branch="main", files=files,
             force_paths=["keep.log"], message="feat: three files")
before = events()
check("the clone has to be named", tool("", reviewer, "commit_auth_post", **order),
      ("ValueError: the recipient is on another machine: pass repo, the local clone that event_fetch put the candidate into", True))
check("a file list that leaves one out", tool("", reviewer, "commit_auth_post", repo=clone, **dict(order, files=files[:2])),
      ("ValueError: files is not exactly what the tree changes", True))
check("another project cannot authorize", tool("", other, "commit_auth_post", repo=clone, **order)[1], True)
check("nor can the executor", tool("box", app, "commit_auth_post", repo=app, **dict(order, recipient=reviewer))[1], True)
check("no authorization was posted", events(), before)
grant = key_of(tool("", reviewer, "commit_auth_post", repo=clone, **order))
check("it came from the reviewer", event(grant)["from_path"], reviewer)

# 5. The executor's machine checks its own files again, then commits.
write(app + "/a.txt", "one\ntwo\nthree\nlater\n")
check("changed since the review: refused", tool("box", app, "commit_auth_apply", event_key=grant)[1], True)
check("and nothing was committed", git(app, "rev-parse", "HEAD"), parent)
write(app + "/a.txt", "one\ntwo\nthree\n")
done = tool("box", app, "commit_auth_apply", event_key=grant)
check("committed", (done[1], done[0].splitlines()[-1]),
      (False, 'receipt: post kind="notice" to %s with reply_to=%s' % (reviewer, grant)))
check("the reviewed tree, on the reviewed parent", [git(app, "rev-parse", "HEAD^{tree}"), git(app, "rev-parse", "HEAD^"),
      git(app, "log", "-1", "--format=%B")], [tree, parent, "feat: three files"])

# 6. Closing an Event deletes what came with it.
check("stored until then", sorted(stored(plan) + stored(receipt)),
      [["candidate.pack"], ["plans/p1/more/patch.diff"], ["plans/p1/plan.md"]])
tool("box", app, "event_done", key=plan)
tool("", reviewer, "event_done", key=receipt)
check("gone", stored(plan) + stored(receipt), [])
check("fetching it again says why not", tool("box", app, "event_fetch", event_key=plan),
      ("ValueError: the Event is closed, and its files went with that; ask the sender to send them again", True))
check("an Event without files", tool("box", app, "event_fetch", event_key=grant), ("nothing came with this Event", False))

# 6b. The other way round: the reviewer is on `box`, the executor next to the daemon.
rpc("node.create", plane="memory", key="clone", labels=["Project"], properties={"path": clone})
write(clone + "/.drsg/env", read(reviewer + "/.drsg/env"))
for machine in ("hub", "box"):
    write(T + "/home-%s/.drsg-memory/commit-auth.json" % machine, json.dumps({"reviewer": "box:" + app}))
git(T, "clone", "-q", T + "/up.git", T + "/box/clone")
write(clone + "/a.txt", "one\nhere\n")
receipt = key_of(tool("", clone, "event_post", recipient="box:" + app, summary="please review", candidate={"files": ["a.txt"]}))
tree = re.search(r"候选 tree ([0-9a-f]{40})", event(receipt)["ref"]).group(1)
tool("box", app, "event_fetch", event_key=receipt, repo=T + "/box/clone")
grant = key_of(tool("box", app, "commit_auth_post", recipient=clone, repo=T + "/box/clone", tree=tree, target_branch="main",
                    parent=git(clone, "rev-parse", "HEAD"), files=["a.txt"], force_paths=[], message="fix: here"))
done = tool("", clone, "commit_auth_apply", event_key=grant)
check("the other way round", (done[1], done[0].splitlines()[-1], git(clone, "rev-parse", "HEAD^{tree}")),
      (False, 'receipt: post kind="notice" to box:%s with reply_to=%s' % (app, grant), tree))

# 6c. A repository that stays where it is: no remote, so only the diff goes. The reviewer has no clone.
for machine in ("hub", "box"):
    write(T + "/home-%s/.drsg-memory/commit-auth.json" % machine, json.dumps({"reviewer": reviewer}))
alone = T + "/box/alone"
write(alone + "/a.txt", "".join("line %d\n" % n for n in range(40)))
write(alone + "/old.txt", KEY + "\nold\n")
write(alone + "/.gitignore", ".drsg/\n")
git(alone, "init", "-q")
git(alone, "add", "-A")
git(alone, "commit", "-qm", "first, with " + KEY)
write(alone + "/.drsg/env", read(reviewer + "/.drsg/env"))
rpc("node.create", plane="memory", key="alone", labels=["Project"], properties={"path": "box:" + alone})
write(alone + "/a.txt", read(alone + "/a.txt").replace("line 20\n", "line twenty\n"))
write(alone + "/old.txt", KEY + "\nnew\n")
write(alone + "/new.txt", "new\n")


def offer(where, files, **more):
    return tool("box", where, "event_post", recipient=reviewer, summary="please review", kind="handoff",
                candidate={"files": files}, **more)


write(alone + "/bad.txt", KEY + "\n")
check("a new token is refused in a diff too", action(offer(alone, ["bad.txt"])), SECRET % "bad.txt")
os.remove(alone + "/bad.txt")
three = ["a.txt", "new.txt", "old.txt"]
receipt = key_of(offer(alone, three))
parent = git(alone, "rev-parse", "HEAD")
tree = re.search(r"候选 tree ([0-9a-f]{40})", event(receipt)["ref"]).group(1)
check("the reader is told that it is a diff", event(receipt)["ref"].endswith(
      "（候选 tree %s 的 diff，先调用 event_fetch 取到本机）" % tree), True)
check("no pack is stored", stored(receipt), [["candidate.diff"]])
got = tool("", reviewer, "event_fetch", event_key=receipt)
where = reviewer + "/.drsg/inbox/%s/candidate.diff" % receipt
check("fetched as a file", (got[1], got[0].splitlines()), (False, [
    "candidate: tree " + tree, "  parent " + parent, "  branch main", '  files ["a.txt", "new.txt", "old.txt"]',
    "  force_paths []", "  read:  " + where, "  masked in it: github-token",
    "  test:  the repository stays on its machine: go by the results in the receipt, and ask its code graph"]))
text = read(where) if os.path.exists(where) else ""
check("it is the change", [line for line in text.splitlines() if line.startswith(("+", "-")) and line[:3] not in ("+++", "---")],
      ["-line 20", "+line twenty", "+new", "-old", "+new"])
check("with ten lines around it", ["\n line %d\n" % n in text for n in (9, 10, 30, 31)], [False, True, True, False])
check("a token that was there before is masked", (KEY in text, "a.txt" in text), (False, True))
order = dict(recipient="box:" + alone, tree=tree, parent=parent, target_branch="main", files=three, force_paths=[],
             message="feat: three")
before = events()
not_that = "ValueError: parent, files or force_paths are not those of the candidate in " + receipt
for name, change in (("another parent", {"parent": "0" * 40}), ("a file list that leaves one out", {"files": three[:2]}),
                     ("another force_paths", {"force_paths": ["new.txt"]})):
    check("authorizing " + name, tool("", reviewer, "commit_auth_post", **dict(order, **change)), (not_that, True))
no_clone = ("ValueError: the recipient is on another machine: pass repo, the local clone that event_fetch put the candidate into", True)
check("a tree that never came", tool("", reviewer, "commit_auth_post", **dict(order, tree="1" * 40)), no_clone)
check("a tree that came from another project", tool("", reviewer, "commit_auth_post", **dict(order, recipient="box:" + app)), no_clone)
check("nothing was posted for these", events(), before)
tool("", reviewer, "event_done", key=receipt)
grant = key_of(tool("", reviewer, "commit_auth_post", **order))
write(alone + "/new.txt", "newer\n")
check("changed since: refused where the repository is", tool("box", alone, "commit_auth_apply", event_key=grant)[1], True)
write(alone + "/new.txt", "new\n")
done = tool("box", alone, "commit_auth_apply", event_key=grant)
check("committed there", (done[1], git(alone, "rev-parse", "HEAD^{tree}"), git(alone, "rev-parse", "HEAD^")), (False, tree, parent))
# Ten lines of context can cut a secret in two, and half of one has no shape to know it by.
pem = "".join(["-----BEGIN PRIVATE" + " KEY-----\n"] + ["Zm9v%02d\n" % n for n in range(20)] + ["-----END PRIVATE" + " KEY-----\n"])
below = "".join(" %d\n" % n for n in range(15))
split = "pass" + "word =\n"
was = {"far.txt": pem + "x = 1\n", "into.txt": pem, "gone.txt": pem, "value.txt": split + "none\n",
       "head.txt": "w" * 60 + " " + KEY + "\n" + below + " x\n"}
now = {"far.txt": pem + "x = 2\n", "into.txt": pem.replace("Zm9v07\n", "Zm9v07\nplain\n"), "gone.txt": "none\n",
       "value.txt": split + "abc123def\n", "head.txt": was["head.txt"].replace(" x\n", " y\n")}
for name in was:
    write(alone + "/" + name, was[name])
git(alone, "add", "-A")
git(alone, "commit", "-qm", "second")
for name in was:
    write(alone + "/" + name, now[name])
before = events()
for name, what in (("far.txt", "a change below a private key"), ("into.txt", "a line put into one"), ("gone.txt", "one taken out"),
                   ("value.txt", "a value on the line after its name")):
    check(what + " is refused", action(offer(alone, [name])), name + " has a secret that runs over several lines, and a diff "
          "can show a part of it that is not recognized; leave this file out, the user has to commit it")
check("nothing was posted for these either", events(), before)
headed = key_of(offer(alone, ["head.txt"]))
tool("", reviewer, "event_fetch", event_key=headed)
text = read(reviewer + "/.drsg/inbox/%s/candidate.diff" % headed)
check("nor does the line git puts after @@ show half a token", (KEY[:12] in text, " x\n+ y\n" in text.replace("\n-", "\n")), (False, True))
# A repository with a remote sends a pack as before, unless it is told not to.
write(app + "/a.txt", "one\ntwo\nthree\nfour\n")
packed = key_of(offer(app, ["a.txt"]))
check("a repository with a remote sends a pack", stored(packed), [["candidate.pack"]])
check("whoever has no clone is told what to ask for", tool("", reviewer, "event_fetch", event_key=packed)[0].splitlines()[-2],
      "  no clone, because the repository has to stay there: after `git config drsg.candidate diff` in it, "
      "the same candidate comes as a diff")
git(app, "config", "drsg.candidate", "diff")
check("unless it is set to diff", stored(key_of(offer(app, ["a.txt"]))), [["candidate.diff"]])
git(app, "config", "drsg.candidate", "dif")
check("another value is not guessed", action(offer(app, ["a.txt"])), "git config drsg.candidate is dif; it can only be diff")

# 7. A name from the graph cannot lead out of the inbox; damage is noticed.
sys.path.insert(0, repo + "/tools")
import event_files                                                          # noqa: E402
for name in ("../x", "/etc/x", "a/../../x", "./x", ""):
    try:
        event_files.save(app, "evt-1", [(name, b"x")])
        said = "written"
    except ValueError as exc:
        said = str(exc)
    check("file name %r" % name, said, "unexpected file name %r" % name)
os.makedirs(app + "/.drsg/inbox/evt-2")
os.symlink(T, app + "/.drsg/inbox/evt-2/out")
try:
    event_files.save(app, "evt-2", [("out/x", b"x")])
    said = "written"
except ValueError as exc:
    said = str(exc)
check("a link in the inbox", (said, os.path.exists(T + "/x")), ("out/x leads out of the inbox", False))
bad = key_of(tool("", reviewer, "event_post", recipient="box:" + app, summary="s", ref="plans/p1/plan.md"))
rpc("node.update", plane="memory", key=bad + "/file/0", set={"text": "do that\n"})
check("a changed text", tool("box", app, "event_fetch", event_key=bad), ("ValueError: plans/p1/plan.md arrived damaged", True))
rpc("node.delete", plane="memory", key=bad + "/file/0")
check("a missing one", tool("box", app, "event_fetch", event_key=bad),
      ("ValueError: 0 of 1 files arrived; ask the sender to send them again", True))

# 6. A model that fills in every optional field gives a candidate without files.
nothing = "\nno candidate was sent: its `files` is empty"
question = key_of(tool("", reviewer, "event_post", recipient="box:" + app, summary="which branch?"))
for name, empty in (("empty lists", {"files": [], "force_paths": []}), ("no force_paths", {"files": []}),
                    ("null", {"files": None, "force_paths": None})):
    answer = tool("box", app, "event_reply", event_key=question, summary="main, " + name, candidate=empty, attach=[], ref="")
    check("a reply with an empty candidate, " + name, (answer[0][-len(nothing):], answer[1]), (nothing, False))
    check("nothing goes with it, " + name, stored(key_of(answer)) if not answer[1] else "refused", [])
answer = tool("box", app, "event_post", recipient="hub:" + reviewer, summary="main", candidate={"files": []})
check("a post with one", (answer[0][-len(nothing):], answer[1]), (nothing, False))
answer = tool("box", app, "event_reply", event_key=question, summary="main")
check("a reply without one says nothing about it", ("candidate" in answer[0], answer[1]), (False, False))
before = events()
for name, wrong, want in (
        ("only force_paths", {"files": [], "force_paths": ["keep.log"]}, "files must be a non-empty list of relative file paths"),
        ("another field", {"files": [], "tree": []}, "candidate takes files and force_paths only"),
        ("files that is no list", {"files": ""}, "files must be a non-empty list of relative file paths")):
    check("still refused, " + name, action(tool("box", app, "event_reply", event_key=question, summary="s", candidate=wrong)), want)
check("nothing was posted for these", events(), before)
print("PASS %d" % passed if not failed else "FAILED %d of %d" % (failed, passed + failed))
sys.exit(1 if failed else 0)
PY
