#!/usr/bin/env bash
# Guards behind codex-hook.py PreToolUse: apply_patch into the reviewer's
# repository, Codex credential files, and commit spellings Codex's own rules
# cannot ask about. The last line is "PASS n/n".
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import concurrent.futures, json, os, subprocess, sys, tempfile

T, TOOLS = os.environ["T"], os.environ["TOOLS"]
total = good = 0
PROJ, OTHER, REVIEWER = T + "/proj", T + "/other", T + "/reviewer"
ARCHIVE = REVIEWER + "/reviews/proj/docs/superpowers"
for path in (PROJ + "/.drsg", PROJ + "/sub", OTHER, ARCHIVE, REVIEWER + "/reviews/x", T + "/mem", T + "/home"):
    os.makedirs(path)
open(PROJ + "/.drsg/env", "w").close()
os.symlink(REVIEWER, PROJ + "/link")
json.dump({"projects": [PROJ]}, open(T + "/mem/codex.json", "w"))
json.dump({"reviewer": REVIEWER}, open(T + "/mem/commit-auth.json", "w"))
ENV = {"PATH": os.environ["PATH"], "HOME": T + "/home", "DRSG_MEM_DIR": T + "/mem", "PYTHONDONTWRITEBYTECODE": "1"}


def verdict(tool, command, cwd=PROJ, start=PROJ):
    """`cwd` is what Codex reports for the command, `start` the session's directory."""
    payload = {"session_id": "s", "turn_id": "t", "hook_event_name": "PreToolUse", "permission_mode": "default",
               "cwd": cwd, "tool_name": tool, "tool_input": {"command": command, "extra": 1}, "tool_use_id": "u"}
    out = subprocess.run([sys.executable, TOOLS + "/codex-hook.py", "PreToolUse"], input=json.dumps(payload),
                         text=True, capture_output=True, cwd=start, env=ENV, timeout=30).stdout
    return json.loads(out)["hookSpecificOutput"] if out.strip() else {}


def reason(*args, **where):
    return verdict(*args, **where).get("permissionDecisionReason", "")


def check(name, got, want):
    global total, good
    total += 1
    good += got == want
    print("ok   " + name if got == want else "FAIL %s: got %r want %r" % (name, got, want))


def patch(*lines):
    return "\n".join(("*** Begin Patch",) + lines + ("*** End Patch",))


def refused(*args, **where):
    return "reviewer repository" in reason(*args, **where)


bad, fine = REVIEWER + "/reviews/x/a.md", ARCHIVE + "/a.md"
P = "apply_patch"
check("P1 a file in the project", refused(P, patch("*** Add File: new.txt", "+hi")), False)
check("P1 a file in the archive", refused(P, patch("*** Add File: " + fine, "+hi")), False)
# A readable file next to it, so that an unknown header is not just an unreadable patch.
for verb, other in (("Add", "Update"), ("Update", "Add"), ("Delete", "Add")):
    check("P2 %s in the reviewer repository" % verb,
          refused(P, patch("*** %s File: ok.txt" % other, "*** %s File: %s" % (verb, bad))), True)
check("P2 moving a file there", refused(P, patch("*** Update File: a.txt", "*** Move to: " + bad, "@@", "-a", "+b")), True)
check("P3 one bad file among good ones",
      refused(P, patch("*** Add File: new.txt", "+hi", "*** Add File: " + fine, "+hi", "*** Add File: " + bad, "+hi")), True)
check("P3 relative to the reported directory",
      refused(P, patch("*** Add File: ../reviewer/reviews/x/a.md", "+hi")), True)
check("P3 through a symlink", refused(P, patch("*** Add File: link/reviews/x/a.md", "+hi")), True)
check("P4 no file header", refused(P, "*** Begin Patch\n*** End Patch"), True)
check("P4 an unlisted project is not judged", refused(P, patch("*** Add File: " + bad, "+hi"), cwd=OTHER, start=OTHER), False)
check("P5 a shell write there", refused("Bash", "touch " + bad), True)
check("P5 the same from a command directory elsewhere", refused("Bash", "touch " + bad, cwd="/tmp"), True)


def category(command):
    text = reason("Bash", command, cwd=OTHER, start=OTHER)
    return text.split("(category: ")[1].split(")")[0] if "(category: " in text else ""


for name in ("auth.json", "config.toml", "config.toml.ccr-backup-2026-11-29T08-10-31-526Z",
             "claude-code-router.config.toml", "auth.json.bak"):
    check("S1 cat ~/.codex/" + name, category("cat ~/.codex/" + name), "codex-config")
check("S1 a glob", category("cat ~/.codex/*.toml") != "", True)
check("S2 counting a key", category("grep -c mcp_servers ~/.codex/config.toml"), "")
check("S2 other files", [category("cat ~/.codex/hooks.json"), category("cat app/config.toml")], ["", ""])

# Codex 0.180.0 checks every ASKED spelling (measured 2026-12-27) and none of
# UNSEEN; a spelling in neither list would run unchecked.
ASKED = ["git commit -m x", "git commit -m 'fix(owner): stop at $x'", 'git commit -m "two words" -- a.txt',
         "cd . && git commit -m x", 'git add a.txt && git commit -m "a" -m "b"', "git push origin main",
         'gh pr create --title "a b"', "git commit -m 'line1\nline2'", "git commit --message=x",
         'git commit -m "[a] *b* (c) ~d"', "git commit -m x || true"]
UNSEEN = ['git -C "$X" commit -m x', "git -c a.b=c push", "X=1 git commit -m x", "X=1; git commit -m x",
          'git commit -m "$X"', "git commit -m x > out", "git commit -m x &", "git commit -m x # note",
          "git commit -m ^x", "git commit -m a\\ b", "(git commit -m x)", "env git commit -m x",
          "time git commit -m x", "if true; then git commit -m x; fi", 'bash -c "git commit -m x"',
          "sh -lc 'git push'", 'eval "git push"', "echo x | xargs git commit -m",
          "git commit -F - <<EOF\nmsg\nEOF", "git commit -m 'x",
          'gh pr create --title "$X"', "env gh pr create"]
READS = ["git log --grep commit", "echo git commit", "git status", 'echo "git commit"', "git show HEAD > out", "ls; git diff"]


DENIAL = """Commit, push and pull request commands go through the session's approval mode, and only this form reaches it: `git commit ...`, `git push ...` or `gh pr create ...` as plain words, without a full path, variables, redirections, subshells or options before the subcommand. To act on another directory set the command's working directory; put a long message in several -m options. Run it in that form now: this is the intended fix, not a bypass.
提交、推送和开 PR 要经过本会话的审批模式，只有普通写法才能送到那里：直接写 `git commit …`、`git push …`、`gh pr create …`，不用完整路径、变量、重定向、子 shell，子命令前不加选项。要在别的目录执行，就设置这条命令的工作目录。现在就按这种写法重新运行：这是正常的改法，不算绕过。"""


def form(command, cwd=OTHER):
    return reason("Bash", command, cwd=cwd, start=cwd) == DENIAL


with concurrent.futures.ThreadPoolExecutor(8) as pool:
    for label, commands, want in (("C1 left to the rules", ASKED, False), ("C2 denied", UNSEEN, True),
                                  ("C3 not a commit", READS, False)):
        wrong = [c for c, got in zip(commands, pool.map(form, commands)) if got != want]
        check("%s (%d spellings)" % (label, len(commands)), wrong, [])
check("C4 the whole denial", reason("Bash", "/usr/bin/git commit -m x", cwd=OTHER, start=OTHER), DENIAL)

# `git -C DIR` before commit or push becomes a `cd` the rules can see.
REWRITTEN = [
    ("git -C . commit -m x", "cd ./. && git commit -m x"),
    ("git -C /a/b push origin main", "cd /a/b && git push origin main"),
    ("git -C '/a b' commit -m 'c  d' -- 'e f'", "cd '/a b' && git commit -m 'c  d' -- 'e f'"),
    ('git -C "a b" commit -m "c"', "cd './a b' && git commit -m \"c\""),
    ("git -C ~/a commit -m x", "cd %s/home/a && git commit -m x" % T),
    ("git -C ../a commit -m x", "cd -P ./../a && git commit -m x"),
    ("git -C - push", "cd ./- && git push"),
    ("git -C /a add f && git -C /a commit -m x", "git -C /a add f && cd /a && git commit -m x"),
    ("git -C /a commit -m x && git -C /b push", "cd /a && git commit -m x && cd /b && git push"),
    ("git -C /a commit -m x; git -C '/a' log -1", "cd /a && git commit -m x; git -C '/a' log -1"),
    ("git -C /a commit -m x || true", "cd /a && git commit -m x || true"),
    ("git -C /a commit -m x | tail -n 3", "cd /a && git commit -m x | tail -n 3"),
]
KEPT = ["true || git -C /a commit -m x", "echo x | git -C /a commit -F -", "git -C /a commit -m x && ls",
        "git -C a commit -m x && git -C b push", "git -C /a commit -m x && tail f", "git -C $X commit -m x",
        "git -C /a* push", "git -C /a -C b push", "git -C /a -c b=c commit -m x", "git -C /a commit -m x > out",
        'git -C /a commit -m "$X"', "git -C /a commit -m x && git status", "git -C ~root push", "(git -C /a push)",
        "git -C /a commit -m x &", 'git -C "" push', "git -C /a commit -m x\nls"]


def changed(command):
    return verdict("Bash", command, cwd=OTHER, start=OTHER).get("updatedInput")


with concurrent.futures.ThreadPoolExecutor(8) as pool:
    got = list(pool.map(changed, [before for before, _ in REWRITTEN]))
    check("C5 rewritten", got, [{"command": after, "extra": 1} for _, after in REWRITTEN])
    check("C6 not rewritten when it could act differently", [c for c, new in zip(KEPT, pool.map(changed, KEPT)) if new], [])
    check("C6 denied instead", [c for c, no in zip(KEPT, pool.map(form, KEPT)) if not no], [])
check("C7 a credential read next to it is still denied",
      category("cat ~/.codex/auth.json; git -C . commit -m x"), "codex-config")


def commits(command):
    """Subjects per repository after running `command` in a fresh tree. `link/..` is `far`, not the tree itself."""
    root = tempfile.mkdtemp(dir=T)
    env = dict(ENV, GIT_CONFIG_GLOBAL="/dev/null", CDPATH=root + "/far", **{
        "GIT_%s_%s" % (who, what): "t@example.invalid" for who in ("AUTHOR", "COMMITTER") for what in ("NAME", "EMAIL")})
    for name in (".", "a b", "far", "far/deep", "far/a b"):
        subprocess.run(["git", "init", "-q", os.path.join(root, name)], env=env, check=True)
    os.symlink("far/deep", root + "/link")
    subprocess.run(["bash", "-c", command], cwd=root, env=env, capture_output=True)
    return [subprocess.run(["git", "-C", os.path.join(root, name), "log", "--format=%s"], env=env,
                           capture_output=True, text=True).stdout for name in (".", "a b", "far", "far/deep", "far/a b")]


SAME = ["git -C 'a b' commit --allow-empty -m one", "git -C link/.. commit --allow-empty -m two",
        "cd link && git -C .. commit --allow-empty -m three", "false && git -C far commit --allow-empty -m four; true",
        "git -C missing commit --allow-empty -m five || true"]
check("C8 commits where the original would", [commits((changed(c) or {}).get("command", "")) for c in SAME], [commits(c) for c in SAME])
check("C8 the cases do commit", sum(any(commits(c)) for c in SAME), 3)
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
