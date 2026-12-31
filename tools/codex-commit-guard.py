#!/usr/bin/env python3
"""PreToolUse guard for Codex: commit, push and PR commands stay askable.

A Codex hook cannot ask. ~/.codex/rules/drsg.rules sends `git commit`, `git push`
and `gh pr create` to the session's approval mode, but it only sees a command that
starts with exactly those words, in a script made of plain words joined by
&&, ||, ; or |. `git -C DIR commit` is rewritten to that form; every other
spelling is denied here, with the one that works.

It stops the usual spellings, not a determined bypass (a script file, an alias).
"""
import json
import os
import re
import shlex
import sys

GIT_VALUE_OPTIONS = ("-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env")
SHELLS = ("bash", "sh", "dash", "zsh", "ksh")
# Commands whose arguments are only text.
TEXT = ("echo", "printf", "grep", "rg", "cat", "ls")
SEPARATOR = re.compile(r"[;&|()\n]+")
# A script cut into blanks, operators and words, quotes kept.
PIECE = re.compile(r"[ \t]+|\|\||&&|[;|]|(?:[^\s;&|'\"]|'[^']*'|\"[^\"]*\")+")
LOOKS_LIKE = re.compile(r"\bgit\b[^\n;&|]*\b(?:commit|push)\b|\bgh\b[^\n;&|]*\bpr\b[^\n;&|]*\bcreate\b")
REASON = ("Commit, push and pull request commands go through the session's approval mode, and only this form reaches it: "
          "`git commit ...`, `git push ...` or `gh pr create ...` as plain words, without a full path, variables, "
          "redirections, subshells or options before the subcommand. To act on another directory set the command's working "
          "directory; put a long message in several -m options. Run it in that form now: this is the intended fix, not a "
          "bypass.\n"
          "提交、推送和开 PR 要经过本会话的审批模式，只有普通写法才能送到那里：直接写 `git commit …`、`git push …`、"
          "`gh pr create …`，不用完整路径、变量、重定向、子 shell，子命令前不加选项。"
          "要在别的目录执行，就设置这条命令的工作目录。现在就按这种写法重新运行：这是正常的改法，不算绕过。")


def split(command):
    lexer = shlex.shlex(command, posix=True, punctuation_chars=";&|()\n")
    lexer.whitespace = " \t\r"
    lexer.whitespace_split = True
    lexer.commenters = ""
    segments = [[]]
    for token in lexer:
        if SEPARATOR.fullmatch(token):
            segments.append([])
        else:
            segments[-1].append(token)
    return [segment for segment in segments if segment]


def write_at(words):
    """Index of the word that starts a commit, push or PR command, or None."""
    for start, word in enumerate(words):
        name, at = os.path.basename(word), start + 1
        if name == "git":
            while at < len(words) and words[at].startswith("-"):
                at += 2 if words[at] in GIT_VALUE_OPTIONS else 1
            if at < len(words) and words[at] in ("commit", "push"):
                return start
        elif name == "gh" and words[at:at + 2] == ["pr", "create"]:
            return start
    return None


def plain(command):
    """Whether Codex splits this script into words its rules can match."""
    quote = ""
    for char in command:
        if quote:
            if char == quote:
                quote = ""
            elif quote == '"' and char in "$`\\":
                return False
        elif char in "'\"":
            quote = char
        elif not (char.isalnum() or char in " \t-_./:,@%+=;&|"):
            return False
    bare = re.sub(r"'[^']*'|\"[^\"]*\"", "", command)
    return not re.search(r"(?<!&)&(?!&)|(?:^|[;&|])\s*\w+=", bare)


def denied(command, depth=0, every=False):
    """Whether Codex's rules would miss a commit, push or PR command in this script;
    with `every`, whether there is one at all (hook_run.consent)."""
    try:
        segments = split(command)
    except ValueError:
        return bool(LOOKS_LIKE.search(command))
    for words in segments:
        if os.path.basename(words[0]) in TEXT:
            continue
        nested = [word for word in words[1:] if re.search(r"\s", word)]
        if nested and depth < 3 and any(os.path.basename(word) in SHELLS + ("eval",) for word in words):
            if any(LOOKS_LIKE.search(word) for word in nested):
                return True
        start = write_at(words)
        if start is None:
            continue
        exact = words[:2] in (["git", "commit"], ["git", "push"]) or words[:3] == ["gh", "pr", "create"]
        if every or not exact or not plain(command):
            return True
    return False


def directory(raw):
    """What `cd` needs to go where `git -C <raw>` goes, or None if that is not certain."""
    quoted = re.fullmatch(r"'([^']+)'|\"([^\"$`\\]+)\"", raw)
    if quoted:
        path = quoted[1] or quoted[2]
    elif re.fullmatch(r"(?:~(?=/|$))?[\w./@%+=:,-]*", raw):
        path = os.path.expanduser(raw)
    else:
        return None
    if not os.path.isabs(path):
        path = "./" + path  # not an option, `-` or a CDPATH entry
    # git follows links before `..`, a plain cd does not.
    return ("-P " if ".." in path.split("/") else "") + shlex.quote(path)


def anywhere(words):
    """Whether this command does the same in any directory."""
    return (words[:2] == ["git", "-C"] and words[2:3] != [] and words[2].lstrip("'\"").startswith("/")
            or words[:1] in (["true"], ["echo"])
            or words[:1] in (["head"], ["tail"]) and all(re.fullmatch(r"-\w+|\d+", word) for word in words[1:]))


def rewrite(command):
    """`command` with each `git -C DIR commit|push` as `cd DIR && git commit|push`,
    which Codex's rules see; None when that could change what it does."""
    pieces = PIECE.findall(command)
    if "".join(pieces) != command:
        return None
    segments = [("", [])]
    for at, piece in enumerate(pieces):
        if piece in ("&&", "||", ";", "|"):
            segments.append((piece, []))
        elif piece.strip():
            segments[-1][1].append(at)
    moved = False
    for before, places in segments:
        words = [pieces[at] for at in places]
        if words[:2] == ["git", "-C"] and words[3:4] in (["commit"], ["push"]):
            target = directory(words[2])
            # `a || cd DIR && git commit` would commit after a succeeded.
            if target is None or before in ("||", "|") or moved and not anywhere(words):
                return None
            pieces[places[0]] = "cd " + target + " && git "
            for at in range(places[0] + 1, places[3]):
                pieces[at] = ""
            moved = True
        elif moved and words and not anywhere(words):
            return None
    result = "".join(pieces)
    return result if moved and not denied(result) else None


def main():
    hook = json.loads(sys.stdin.read())
    command = hook["tool_input"].get("command") if hook.get("tool_name") == "Bash" else None
    if isinstance(command, str) and denied(command):
        plain_form = rewrite(command)
        verdict = {"permissionDecision": "deny", "permissionDecisionReason": REASON}
        if plain_form:
            # "allow" is what a rewrite needs; the rules still judge the new command.
            verdict = {"permissionDecision": "allow", "updatedInput": dict(hook["tool_input"], command=plain_form)}
        print(json.dumps({"hookSpecificOutput": dict(verdict, hookEventName="PreToolUse")}, ensure_ascii=False))


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
