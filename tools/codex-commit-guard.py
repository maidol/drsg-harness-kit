#!/usr/bin/env python3
"""PreToolUse guard for Codex: commit, push and PR commands stay askable.

A Codex hook cannot ask, only deny. ~/.codex/rules/drsg.rules asks before
`git commit`, `git push` and `gh pr create`, but it only sees a command that
starts with exactly those words, in a script made of plain words joined by
&&, ||, ; or |. Every other spelling is denied here, with the one that works.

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
LOOKS_LIKE = re.compile(r"\bgit\b[^\n;&|]*\b(?:commit|push)\b|\bgh\b[^\n;&|]*\bpr\b[^\n;&|]*\bcreate\b")
REASON = ("Commit, push and pull request commands are approved by the user one at a time, and only this form can "
          "be asked about: `git commit ...`, `git push ...` or `gh pr create ...` as plain words, without -C or "
          "other options before the subcommand, variables, redirections, subshells or a full path. To act on "
          "another directory set the command's working directory; put a long message in several -m options. "
          "Run it in that form now: this is the intended fix, not a bypass, and its approval prompt asks the user.\n"
          "提交、推送和开 PR 要由用户逐次批准，只有普通写法才能弹出询问：直接写 `git commit …`、`git push …`、"
          "`gh pr create …`，前面不加 -C 等选项，不用变量、重定向、子 shell 或完整路径。"
          "要在别的目录执行，就设置这条命令的工作目录。"
          "现在就按这种写法重新运行：这是正常的改法，不算绕过，随后弹出的询问框会征求用户同意。")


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


def denied(command, depth=0):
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
        if not exact or not plain(command):
            return True
    return False


def main():
    hook = json.loads(sys.stdin.read())
    command = hook["tool_input"].get("command") if hook.get("tool_name") == "Bash" else None
    if isinstance(command, str) and denied(command):
        print(json.dumps({"hookSpecificOutput": {
            "hookEventName": "PreToolUse", "permissionDecision": "deny",
            "permissionDecisionReason": REASON}}, ensure_ascii=False))


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass
