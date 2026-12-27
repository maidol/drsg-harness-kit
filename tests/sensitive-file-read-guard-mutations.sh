#!/usr/bin/env bash
# Targeted mutations for tools/sensitive-file-read-guard.py. Each mutant runs
# only its paired case in sensitive-file-read-guard.sh, first on an unmutated
# copy (NOT RUN unless that passes), then on the mutant (must turn red).
# MUTATION_SELF_TEST=1 adds a no-op mutant that must be reported as SURVIVED.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SOURCE="$HERE/../tools/sensitive-file-read-guard.py"
TEST="$HERE/sensitive-file-read-guard.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
KILLED=0
SURVIVED=0
NOT_RUN=0
EXPECTED=82

run_mutation() {
  local name="$1" only="$2" variant="$3" copy="$T/$1.py"
  local control="$T/$name.control.out" control_rc=0
  cp "$SOURCE" "$copy"
  ONLY="$only" SENSITIVE_GUARD="$copy" bash "$TEST" >"$control" 2>&1 || control_rc=$?
  if [ "$control_rc" -ne 0 ] || ! grep -q '^ok ' "$control"; then
    printf 'NOT RUN %s (unmutated paired case did not pass; exit %s)\n' "$name" "$control_rc"
    NOT_RUN=$((NOT_RUN + 1))
    return
  fi
  if ! python3 - "$copy" "$variant" <<'PY'
import sys
path, variant = sys.argv[1:]
text = open(path, encoding="utf-8").read()
pairs = {
    "no-mcp-json": ('    if base == ".mcp.json":\n        return "mcp-config"\n', ""),
    "no-example-allow": ('{"example", "sample", "template"} & set(parts[1:])', "False"),
    "no-grep-quiet": ("def _grep_quiet(args):\n", "def _grep_quiet(args):\n    return False\n"),
    "no-pipe-split": ('"|&", "|", ";"', '"|&", ";"'),
    "no-subst": ("            out.extend(_split(text[i + 2:end], depth + 1))\n", ""),
    "read-allows": ('        return category(inp.get("file_path"))\n', "        return None\n"),
    "switch-ignored": ('    if os.environ.get("DRSG_SENSITIVE_READ_GUARD_DISABLED") == "1":\n        return\n', ""),
    "grep-pattern-as-file": ("            positional = positional[1:]  # the first one is the pattern\n", "            pass\n"),
    "redirect-target-read": ('        elif re.fullmatch(r"\\d*>>?", a):  # `> file`: written, not read\n            skip = True\n', ""),
    "jq-keys-denied": ('JQ_STRUCTURE = {"keys", "keys_unsorted", "length", "type"}', "JQ_STRUCTURE = set()"),
    "jq-path-any-field": ("    return bool(named) and named[-1] in JQ_SAFE_FIELDS\n", "    return bool(named)\n"),
    "jq-path-not-allowed": ("            return _jq_path_safe(path), path\n", "            return False, path\n"),
    "jq-known-path-inherits": ("        if known:\n", "        if False:\n"),
    "jq-hooks-root": ('    if path[:1] == ("hooks",):\n', "    if False:\n"),
    "jq-hook-fields-any": ("        if all(p in JQ_HOOK_FIELDS for p in path[2:] if isinstance(p, str)):\n", "        if True:\n"),
    "jq-comma-any": ("            s, _ = self.alt(ctx)\n            safe, path = safe and s, None\n", "            s, _ = self.alt(ctx)\n            safe, path = safe or s, None\n"),
    "jq-compare-passes": ("            self.arith(ctx)\n            result = (True, None)\n", "            s, _ = self.arith(ctx)\n            result = (result[0] and s, None)\n"),
    "jq-unknown-fn-safe": ("            return ctx[0] and all(s for s, _ in args), None\n        raise _JqUnsafe()\n", "            return ctx[0] and all(s for s, _ in args), None\n        return True, None\n"),
    "jq-interp-safe": ('"interp" if "\\\\(" in lit else "str"', '"str"'),
    "heredoc-body-parsed": ("                i = _skip_heredocs(text, i, heredocs)\n", "                heredocs.clear()\n"),
    "heredoc-never-ends": ("            if (line.lstrip(\"\\t\") if strip else line) == word:\n", "            if False:\n"),
    "jq-arg-values-as-files": ("        if a in JQ_ARG2:\n", "        if False:\n"),
    "jq-undefined-var-safe": ("            if value in self.vars:\n", "            if True:\n"),
    "jq-rawfile-ignored": ("                files.extend(args[i + 2:i + 3])  # the file is read\n", "                pass\n"),
    "jq-interp-bodies-ignored": ('                safe = safe and s\n            return safe, None\n        if kind == "var":', '                pass\n            return safe, None\n        if kind == "var":'),
    "jq-entries-any-field": ('            if name == "key":\n', "            if True:\n"),
    "jq-redirect-file-ignored": ("            if stdout_target and category(a):\n                to_file = True\n", "            if stdout_target and category(a):\n                pass\n"),
    "jq-redirect-any-target": ("            if stdout_target and category(a):\n", "            if stdout_target:\n"),
    "copy-suffix-ignored": ('COPY_SUFFIX = re.compile(r"\\.(?:new|tmp|bak|orig|old|save)(?:[-.][\\w.-]*)?$")', 'COPY_SUFFIX = re.compile(r"(?!)")'),
    "jq-empty-unsafe": ('        if name in ("true", "false", "null", "empty"):\n', '        if name in ("true", "false", "null"):\n'),
    "jq-slice-end-required": ('                            if not self.peek("]"):\n                                self.pipe(ctx)\n', '                            self.pipe(ctx)\n'),
    "jq-slice-start-required": ('                        if not self.peek(":"):\n                            self.pipe(ctx)\n', '                        self.pipe(ctx)\n'),
    "jq-hook-asyncrewake-missing": ('"statusMessage", "asyncRewake"}', '"statusMessage"}'),
    "jq-section-permissions-off": ('JQ_SETTINGS_SECTIONS = {"permissions", "autoMode", "statusLine"}', 'JQ_SETTINGS_SECTIONS = {"autoMode", "statusLine"}'),
    "jq-section-automode-off": ('JQ_SETTINGS_SECTIONS = {"permissions", "autoMode", "statusLine"}', 'JQ_SETTINGS_SECTIONS = {"permissions", "statusLine"}'),
    "jq-section-statusline-off": ('JQ_SETTINGS_SECTIONS = {"permissions", "autoMode", "statusLine"}', 'JQ_SETTINGS_SECTIONS = {"permissions", "autoMode"}'),
    "jq-section-any-depth": ('        if known and path[0] in self.sections:\n', '        if known and any(p in self.sections for p in path):\n'),
    "jq-section-any-file": ('all(c == "claude-config" for c in hits)', 'True'),
    "jq-slurp-unbound": ("                slurps.extend(args[i + 1:i + 2])\n", "                pass\n"),
    "jq-slurp-root-safe": ("                return False, ()  # `$name[0]`", "                return True, ()  # `$name[0]`"),
    "jq-update-token-missing": ('("//", "==", "!=", "<=", ">=", "|=")', '("//", "==", "!=", "<=", ">=")'),
    "jq-update-ignores-input": ("        return ctx[0] and right, None\n", "        return right, None\n"),
    "jq-if-else-ignored": ("            safe = safe and s\n        else:\n            safe = safe and ctx[0]\n", "            pass\n        else:\n            safe = safe and ctx[0]\n"),
    "jq-if-missing-else-safe": ("            safe = safe and ctx[0]\n", "            pass\n"),
    "jq-map-values-safe": ("            # An object with the input's keys and f of each value.\n            return args[0][0] if args else False, None\n", "            # An object with the input's keys and f of each value.\n            return True, None\n"),
    "jq-del-ignores-input": ("            # The input with some paths removed: no more than the input.\n            return ctx\n", "            # The input with some paths removed: no more than the input.\n            return True, None\n"),
    "jq-with-entries-any": ("            if args[0][1] != entries:\n", "            if False:\n"),
    "jq-as-binds-safe": ("        self.bound[name] = term\n", "        self.bound[name] = (True, None)\n"),
    "grep-count-any-wc": ('== ["wc", "-l"])', '[:1] == ["wc"])'),
    "grep-count-any-depth": ("(nxt_depth == depth and bool(argv)", "(bool(argv)"),
    "part-line-ignores-count": ("        if cat and not _counted(parts, number - 1):\n", "        if cat:\n"),
    "keyword-not-skipped": ("        if a in KEYWORDS or ASSIGNMENT.match(a):\n", "        if ASSIGNMENT.match(a):\n"),
    "keyword-then-missing": ('KEYWORDS = {"if", "then", "else",', 'KEYWORDS = {"if", "else",'),
    "paren-not-split": ('"&", "\\n", "(", ")")', '"&", "\\n")'),
    "timeout-not-wrapper": ('WRAPPER_VALUE_OPTS = {"timeout": {"-k", "-s", "--kill-after", "--signal"},\n                      "nice"', 'WRAPPER_VALUE_OPTS = {"nice"'),
    "timeout-duration-kept": ('            if name == "timeout":\n                i += 1  # the duration\n', ""),
    "wrapper-option-value-kept": ("                i += 2 if argv[i] in opts else 1\n", "                i += 1\n"),
    "assignment-not-bound": ("            env[name] = [value]\n", "            pass\n"),
    "assignment-appends": ("            env[name] = [value]\n", "            env.setdefault(name, []).append(value)\n"),
    "export-not-bound": ('    if argv[:1] == ["export"]:\n        argv = argv[1:]\n', ""),
    "for-not-bound": ('    elif len(argv) >= 3 and argv[0] == "for" and argv[2] == "in":\n', "    elif False:\n"),
    "for-first-value-only": ('        env[argv[1]] = argv[3:] or [""]\n', '        env[argv[1]] = argv[3:4] or [""]\n'),
    "expand-not-applied": ("        for variant in _expand(seg, env):\n", "        for variant in [seg]:\n"),
    "var-ref-no-braces": ('VAR_REF = re.compile(r"\\$(?:\\{([A-Za-z_][A-Za-z0-9_]*)\\}|([A-Za-z_][A-Za-z0-9_]*))")', 'VAR_REF = re.compile(r"\\$()([A-Za-z_][A-Za-z0-9_]*)")'),
    "single-quotes-expanded": ("        if quote == \"'\":\n            quote = None if c == \"'\" else quote\n", "        if False:\n            pass\n"),
    "glob-not-checked": ("        if not GLOB_CHARS.search(word):\n            continue\n", "        if True:\n            continue\n"),
    "glob-bracket-off": ('GLOB_CHARS = re.compile(r"[*?\\[]")', 'GLOB_CHARS = re.compile(r"[*?]")'),
    "glob-dotglob": ('    if name.startswith(".") and not pattern.startswith("."):\n        return False\n', ""),
    "glob-bare-star-any": ("            if need is None and not literal:\n", "            if False:\n"),
    "glob-settings-any-dir": ("            if need and not (", "            if False and not ("),
    "braces-not-expanded": ('    m = re.search(r"\\{([^{}]*,[^{}]*)\\}", word)\n', "    m = None\n"),
    "reader-glob-ignored": ("        hits = [arg_category(a) for a in positional if arg_category(a)]\n        return hits[0] if hits else None\n", "        hits = [category(a) for a in positional if category(a)]\n        return hits[0] if hits else None\n"),
    "grep-glob-ignored": ("        hits = [arg_category(a) for a in positional if arg_category(a)]\n        return hits[0] if hits and not", "        hits = [category(a) for a in positional if category(a)]\n        return hits[0] if hits and not"),
    "jq-glob-ignored": ("    hits = [arg_category(a) for a in files if arg_category(a)]\n", "    hits = [category(a) for a in files if category(a)]\n"),
    "shell-c-ignored": ("    if cmd in SHELLS:\n        return _shell_c_category(argv, depth)\n", ""),
    "shell-c-exact-flag": ('re.fullmatch(r"-[A-Za-z]*c[A-Za-z]*", a)', 'a == "-c"'),
    "part-line-raw-argv0": ("            program = os.path.basename(_strip_prefix(shlex.split(seg, posix=True))[0])\n", "            program = os.path.basename(shlex.split(seg, posix=True)[0])\n"),
    "memory-env-project-missing": ('MEMORY_DIRS = (".drsg", ".drsg-memory")', 'MEMORY_DIRS = (".drsg-memory",)'),
    "memory-env-user-missing": ('MEMORY_DIRS = (".drsg", ".drsg-memory")', 'MEMORY_DIRS = (".drsg",)'),
    "memory-env-any-dir": ('    if base == "env" and parent in MEMORY_DIRS:\n', '    if base == "env":\n'),
    "memory-env-glob-missing": ('GLOB_NAMES += [(name, "env") for name in MEMORY_DIRS]\n', ""),
    "no-op": ("def category(path):\n", "def category(path):  # no-op\n"),
}
old, new = pairs[variant]
if text.count(old) != 1:
    raise SystemExit("mutation target not unique: " + variant)
with open(path, "w", encoding="utf-8") as out:
    out.write(text.replace(old, new))
PY
  then
    printf 'NOT RUN %s (mutation setup failed)\n' "$name"
    NOT_RUN=$((NOT_RUN + 1))
    return
  fi
  if ONLY="$only" SENSITIVE_GUARD="$copy" bash "$TEST" >"$T/$name.out" 2>&1; then
    printf 'SURVIVED %s (%s)\n' "$name" "$only"
    SURVIVED=$((SURVIVED + 1))
  else
    printf 'killed %s (%s)\n' "$name" "$only"
    KILLED=$((KILLED + 1))
  fi
}

run_mutation no-mcp-json "incident 10-19: cat .mcp.json || true" no-mcp-json
run_mutation no-example-allow "example env" no-example-allow
run_mutation no-grep-quiet "grep -c" no-grep-quiet
run_mutation no-pipe-split "reader after a pipe" no-pipe-split
run_mutation no-subst "echo \$(cat .mcp.json)" no-subst
run_mutation read-allows "Read .mcp.json" read-allows
run_mutation switch-ignored "disabled switch" switch-ignored
run_mutation grep-pattern-as-file "grep pattern that looks like a file" grep-pattern-as-file
run_mutation redirect-target-read "writing an env file with a heredoc" redirect-target-read
run_mutation jq-keys-denied "jq keys" jq-keys-denied
run_mutation jq-path-any-field "jq path to a header value" jq-path-any-field
run_mutation jq-path-not-allowed "jq path to server url" jq-path-not-allowed
run_mutation jq-known-path-inherits "jq string built from fields" jq-known-path-inherits
run_mutation jq-hooks-root "jq hook objects" jq-hooks-root
run_mutation jq-hook-fields-any "jq string built from fields" jq-hook-fields-any
run_mutation jq-comma-any "jq comma with an unsafe side" jq-comma-any
run_mutation jq-compare-passes "jq comparison prints only a boolean" jq-compare-passes
run_mutation jq-unknown-fn-safe "jq unknown function" jq-unknown-fn-safe
run_mutation jq-interp-safe "jq string interpolation" jq-interp-safe
run_mutation heredoc-body-parsed "heredoc body is data" heredoc-body-parsed
run_mutation heredoc-never-ends "command after the heredoc terminator" heredoc-never-ends
run_mutation jq-arg-values-as-files "jq --arg index (10-22 02:21)" jq-arg-values-as-files
run_mutation jq-undefined-var-safe "jq --rawfile variable" jq-undefined-var-safe
run_mutation jq-rawfile-ignored "jq --rawfile variable" jq-rawfile-ignored
run_mutation jq-interp-bodies-ignored "jq interpolation with an unsafe part" jq-interp-bodies-ignored
run_mutation jq-entries-any-field "jq to_entries value" jq-entries-any-field
run_mutation jq-redirect-file-ignored "jq edit written to a new file (10-22 08:01)" jq-redirect-file-ignored
run_mutation jq-redirect-any-target "jq output copied to a plain file" jq-redirect-any-target
run_mutation copy-suffix-ignored "cat a dated backup" copy-suffix-ignored
run_mutation jq-empty-unsafe "jq // empty after a safe path (10-27 08:39)" jq-empty-unsafe
run_mutation jq-slice-end-required "jq open slice then length (10-27 07:42)" jq-slice-end-required
run_mutation jq-slice-start-required "jq slice without a start then length" jq-slice-start-required
run_mutation jq-hook-asyncrewake-missing "jq hook asyncRewake (10-24 05:35)" jq-hook-asyncrewake-missing
run_mutation jq-section-permissions-off "jq permissions allow list (10-24 12:23)" jq-section-permissions-off
run_mutation jq-section-automode-off "jq autoMode allow list (10-20 17:30)" jq-section-automode-off
run_mutation jq-section-statusline-off "jq statusLine object (10-27 08:38)" jq-section-statusline-off
run_mutation jq-section-any-depth "jq permissions below the top level" jq-section-any-depth
run_mutation jq-section-any-file "jq permissions in .mcp.json" jq-section-any-file
run_mutation jq-slurp-unbound "jq --slurpfile then a count (12-12 S1)" jq-slurp-unbound
run_mutation jq-slurp-root-safe "jq --slurpfile prints the whole file" jq-slurp-root-safe
run_mutation jq-update-token-missing "jq --slurpfile edit then compare (12-04 16:35)" jq-update-token-missing
run_mutation jq-update-ignores-input "jq update prints the whole file" jq-update-ignores-input
run_mutation jq-if-else-ignored "jq if with an else that prints env" jq-if-else-ignored
run_mutation jq-if-missing-else-safe "jq if without else on env" jq-if-missing-else-safe
run_mutation jq-map-values-safe "jq map_values of env" jq-map-values-safe
run_mutation jq-del-ignores-input "jq del on the whole file" jq-del-ignores-input
run_mutation jq-with-entries-any "jq with_entries that changes values" jq-with-entries-any
run_mutation jq-as-binds-safe "jq as binding of an env value" jq-as-binds-safe
run_mutation grep-count-any-wc "grep piped into wc -c" grep-count-any-wc
run_mutation grep-count-any-depth "grep piped into a reader with wc -l in a substitution" grep-count-any-depth
run_mutation part-line-ignores-count "P9 part line skips a counted grep" part-line-ignores-count
run_mutation keyword-not-skipped "for body reads a file" keyword-not-skipped
run_mutation keyword-then-missing "then branch reads a file" keyword-then-missing
run_mutation paren-not-split "subshell reads a file" paren-not-split
run_mutation timeout-not-wrapper "timeout wraps a reader" timeout-not-wrapper
run_mutation timeout-duration-kept "timeout -k wraps a reader" timeout-duration-kept
run_mutation wrapper-option-value-kept "nice -n wraps a reader" wrapper-option-value-kept
run_mutation assignment-not-bound "variable assigned a sensitive name" assignment-not-bound
run_mutation assignment-appends "last assignment wins" assignment-appends
run_mutation export-not-bound "exported variable" export-not-bound
run_mutation for-not-bound "for list of sensitive files" for-not-bound
run_mutation for-first-value-only "for list with the sensitive file second" for-first-value-only
run_mutation expand-not-applied "quoted variable after &&" expand-not-applied
run_mutation var-ref-no-braces "braced variable to jq" var-ref-no-braces
run_mutation single-quotes-expanded "shell variable inside a single-quoted jq filter" single-quotes-expanded
run_mutation glob-not-checked "glob .mcp*" glob-not-checked
run_mutation glob-bracket-off "bracket glob" glob-bracket-off
run_mutation glob-dotglob "glob *.json outside .claude" glob-dotglob
run_mutation glob-bare-star-any "grep -rn over bare *" glob-bare-star-any
run_mutation glob-settings-any-dir "glob *.json outside .claude" glob-settings-any-dir
run_mutation braces-not-expanded "brace expansion" braces-not-expanded
run_mutation reader-glob-ignored "glob settings*.json in .claude" reader-glob-ignored
run_mutation grep-glob-ignored "grep -rn over settings*.json (12-01 07:24)" grep-glob-ignored
run_mutation jq-glob-ignored "jq on a glob" jq-glob-ignored
run_mutation shell-c-ignored "bash -c reads a file" shell-c-ignored
run_mutation shell-c-exact-flag "bash -lc with a for loop" shell-c-exact-flag
run_mutation part-line-raw-argv0 "P10 part line names the reader after a keyword" part-line-raw-argv0
run_mutation part-line-raw-argv0-wrapper "P11 part line names the reader after a wrapper" part-line-raw-argv0
run_mutation memory-env-project-missing "project memory env" memory-env-project-missing
run_mutation memory-env-user-missing "user memory env" memory-env-user-missing
run_mutation memory-env-any-dir "env outside a memory directory" memory-env-any-dir
run_mutation memory-env-glob-missing "glob on a project memory env" memory-env-glob-missing
if [ "${MUTATION_SELF_TEST:-0}" = 1 ]; then
  EXPECTED=$((EXPECTED + 1))
  run_mutation self-test-noop "incident 10-19: cat .mcp.json || true" no-op
fi

if [ "$NOT_RUN" -gt 0 ] || [ "$((KILLED + SURVIVED))" -lt "$EXPECTED" ]; then
  printf 'MUTATION RESULT: NOT RUN (%d; killed %d/%d)\n' "$NOT_RUN" "$KILLED" "$EXPECTED"
  exit 2
fi
if [ "$SURVIVED" -gt 0 ]; then
  printf 'MUTATION RESULT: SURVIVED (%d)\n' "$SURVIVED"
  exit 1
fi
printf 'MUTATION RESULT: ALL KILLED (%d)\n' "$KILLED"
