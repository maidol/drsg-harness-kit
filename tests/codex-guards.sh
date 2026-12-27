#!/usr/bin/env bash
# Guards behind codex-hook.py PreToolUse: apply_patch into the reviewer's
# repository, Codex credential files, and commit spellings Codex's own rules
# cannot ask about. The last line is "PASS n/n".
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
TOOLS="$(cd "${TOOLS:-$HERE/../tools}" && pwd)" T="$(cd "$T" && pwd -P)" PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import concurrent.futures, json, os, subprocess, sys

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


def reason(tool, command, cwd=PROJ, start=PROJ):
    """`cwd` is what Codex reports for the command, `start` the session's directory."""
    payload = {"session_id": "s", "turn_id": "t", "hook_event_name": "PreToolUse", "permission_mode": "default",
               "cwd": cwd, "tool_name": tool, "tool_input": {"command": command}, "tool_use_id": "u"}
    out = subprocess.run([sys.executable, TOOLS + "/codex-hook.py", "PreToolUse"], input=json.dumps(payload),
                         text=True, capture_output=True, cwd=start, env=ENV, timeout=30).stdout
    return json.loads(out)["hookSpecificOutput"]["permissionDecisionReason"] if out.strip() else ""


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

# Codex 0.180.0 asks about every ASKED spelling (measured 2026-12-27) and about
# none of UNSEEN; a spelling in neither list would run without a question.
ASKED = ["git commit -m x", "git commit -m 'fix(owner): stop at $x'", 'git commit -m "two words" -- a.txt',
         "cd . && git commit -m x", 'git add a.txt && git commit -m "a" -m "b"', "git push origin main",
         'gh pr create --title "a b"', "git commit -m 'line1\nline2'", "git commit --message=x",
         'git commit -m "[a] *b* (c) ~d"', "git commit -m x || true"]
UNSEEN = ["git -C . commit -m x", "git -c a.b=c push", "X=1 git commit -m x", "X=1; git commit -m x",
          'git commit -m "$X"', "git commit -m x > out", "git commit -m x &", "git commit -m x # note",
          "git commit -m ^x", "git commit -m a\\ b", "(git commit -m x)", "env git commit -m x",
          "time git commit -m x", "if true; then git commit -m x; fi", 'bash -c "git commit -m x"',
          "sh -lc 'git push'", 'eval "git push"', "echo x | xargs git commit -m",
          "git commit -F - <<EOF\nmsg\nEOF", "git commit -m 'x",
          'gh pr create --title "$X"', "env gh pr create"]
READS = ["git log --grep commit", "echo git commit", "git status", 'echo "git commit"', "git show HEAD > out", "ls; git diff"]


FIXES = ["Run it in that form now: this is the intended fix, not a bypass, and its approval prompt asks the user.",
         "现在就按这种写法重新运行：这是正常的改法，不算绕过，随后弹出的询问框会征求用户同意。"]


def form(command, cwd=OTHER):
    return "approved by the user one at a time" in reason("Bash", command, cwd=cwd, start=cwd)


with concurrent.futures.ThreadPoolExecutor(8) as pool:
    for label, commands, want in (("C1 left to the rules", ASKED, False), ("C2 denied", UNSEEN, True),
                                  ("C3 not a commit", READS, False)):
        wrong = [c for c, got in zip(commands, pool.map(form, commands)) if got != want]
        check("%s (%d spellings)" % (label, len(commands)), wrong, [])
lines = reason("Bash", "git -C . commit -m x", cwd=OTHER, start=OTHER).splitlines()
check("C4 the denial says what to run next", [line[-len(want):] for line, want in zip(lines, FIXES)], FIXES)
print("PASS %d/%d" % (good, total))
sys.exit(good != total)
PY
