# drsg-harness-kit

[中文版](README.zh-CN.md)

The agent side of DrSG, as one repository: a shared long-term memory layer for
Claude Code (hooks + a daemon + cross-project to-dos), a per-repository code
graph with a router that puts several graphs behind one MCP surface, and the
scripts that install both on a machine that has neither.

**Linux only.** The daemon controllers identify a running daemon by the process
holding the database LOCK, found through `/proc/<pid>/fd`; there is no
equivalent elsewhere, so `install-drsg.sh` refuses any other platform rather
than installing a binary that would fail later. `setup.sh` writes into `$HOME` —
read it before running it.

## Layout

| Path | What it is |
|---|---|
| `tools/` | everything that RUNS. This directory is what lands in `~/.drsg-memory/tools/`. |
| `tools/templates/hooks/` | the four Claude Code hooks, copied into each project by `tools/install.sh` |
| `skills/codegraph/` | operating the code graph — installed under `~/.claude/skills/` |
| `skills/agent-efficiency-retro/` | retrospective on why a session was slow: tool-call counts, calls per turn, latency vs context size, for Claude Code and Codex — installed under `~/.claude/skills/` |
| `skills/diagram-conventions/` | choosing architecture / workflow / sequence diagrams by the connective in the sentence — installed under `~/.claude/skills/`. The third-party `archify` skill is not ours to ship, so its pointer to this one is a hand-added `<!-- local: diagram-conventions -->` block at the end of its SKILL.md; re-add it after reinstalling archify |
| `claude/AGENT-EFFICIENCY.md` | agent efficiency rules, copied to `~/.claude/` and `@`-imported by the global CLAUDE.md (setup step 2) |
| `claude/CROSS-PROJECT-REVIEW.md` | full cross-project workflow for reviewer and dual-role sessions, copied to `~/.claude/` but **not** `@`-imported (setup step 2) |
| `claude/CROSS-PROJECT-EXECUTION.md` | short rules for executor handoffs, design/plan review, acceptance and assistance, copied to `~/.claude/` but **not** `@`-imported (setup step 2) |
| `claude/CROSS-PROJECT-COMMIT.md` | short rules for executor commit authorization, copied to `~/.claude/` but **not** `@`-imported (setup step 2) |
| `claude/MAIN-BRANCH-WORKFLOW.md` | user-level primary-worktree/current-branch workflow, installed by default and independently toggleable |
| `docs/{en,zh}/src/` | the guide, with five diagrams |
| `setup.sh` | install on a fresh machine — runs from an unpacked bundle |
| `remote-setup.sh` | set a second machine up for a reviewer on this one, in one command |
| `pack.sh` | build that bundle |
| `release.sh` | check, package, and publish a versioned release |
| `install-drsg.sh` | download a `drsg` binary when the machine has none |
| `tools/codegraph-router-setup.sh` | opt-in router MCP setup for hub projects |
| `tools/codegraph-usage-setup.sh` | opt-in native/routed usage-report Stop hook |

## Release (maintainers)

Run `check` first, then write the release notes. `publish` pushes and publicly publishes a GitHub Release; run it only after explicit user authorization.

```bash
./release.sh check v1.7.1 --tested-tree <tree>
./release.sh publish v1.7.1 --notes <notes file>
```

## Install

On a machine that has none of this:

```bash
./pack.sh                                   # writes dist/drsg-harness-kit-<ver>.tar.gz
tar xzf dist/drsg-harness-kit-*.tar.gz -C /tmp
/tmp/drsg-harness-kit-*/setup.sh --project /path/to/project --repo /path/to/repo
```

If you downloaded the bundle from a release instead, check it first, in the directory that holds both files (releases after v1.19.0):

```bash
sha256sum -c drsg-harness-kit-*.tar.gz.sha256
```

Re-running setup for an installed project reuses its `.drsg/env` credential
inside the installer: it is not printed or passed as a command-line argument.
The `drsg-events` MCP entry is refreshed; an existing `drsg` entry is preserved.
If `drsg` is missing, setup writes it straight into `~/.claude.json` (or
`$CLAUDE_CONFIG_DIR/.claude.json`), keeping the token out of argv and output.
A new project joining a running daemon needs no `--token`: setup reads the token
the daemon persisted in `~/.drsg-memory/env` and uses it only after the daemon
accepts it. `--token <t>` is still needed when that file is missing or belongs
to another daemon; the installer never mints a replacement, because that
invalidates every client config already written. `install.sh --audit` reports a
project whose `drsg` entry is missing or whose token differs from its
`.drsg/env` (compared by hash, never printed).

```bash
./setup.sh --project /path/to/new-project   # joins the running daemon, no --token
```

`setup.sh` also installs `claude/MAIN-BRANCH-WORKFLOW.md` as user-level
instructions by default, independently of the skills installation option. It
applies to the primary worktree's currently checked-out branch, which may not
be named `main`; it never switches branches, and it is not an enforcement
sandbox. To opt out,
pass `--no-main-branch-workflow` or run the standalone toggle. The opt-out is
remembered in `$CLAUDE_CONFIG_DIR/.main-branch-workflow.disabled` (normally
`~/.claude/.main-branch-workflow.disabled`); `status` reports the current state.
A hand-written duplicate remains yours to remove if redundant.
On a non-default branch the rule asks once before a session's first commit; a
reviewer's `验收通过并授权提交` handoff whose target branch equals the current
branch counts as that confirmation, so the executor commits without asking.

```bash
/tmp/drsg-harness-kit-*/setup.sh --no-main-branch-workflow  # opt out during setup
~/.drsg-memory/tools/main-branch-workflow-config.sh status
~/.drsg-memory/tools/main-branch-workflow-config.sh disable
~/.drsg-memory/tools/main-branch-workflow-config.sh enable
```

When reconnecting, `claude -c` continues the most recent session in the current
directory and takes no session ID; use `claude -r <session-id>` to resume by ID.
If the session runs in a worktree, `/exit` returns to the primary worktree but
does not terminate Claude Code. Prefer `tmux attach` to reconnect to an existing
process when one is running.

## Agent efficiency rules

`claude/AGENT-EFFICIENCY.md` is the always-loaded layer for high-risk rules and
is capped at 3,500 estimated tokens. `setup.sh` copies it and the two on-demand
files to `~/.claude/`; only the resident file is imported by the global
`CLAUDE.md`.

- When a test command or result occurs, or Edit/MultiEdit reports an unmatched
  anchor or no change, read `~/.claude/AGENT-EFFICIENCY-TESTING.md`.
- When a command reports ENOSPC, before a production/external write, or when
  handling a file that may contain credentials, read
  `~/.claude/AGENT-EFFICIENCY-OPERATIONS.md`.
- Use cross-project rules only when a reviewer is configured or named by the
  current task; otherwise, do not assume a reviewer.
- For handoffs, design/plan review, acceptance or assistance, read only
  `~/.claude/CROSS-PROJECT-EXECUTION.md`.
- When receiving commit authorization and preparing to commit, read only
  `~/.claude/CROSS-PROJECT-COMMIT.md`.
- Reviewer-role or dual-role sessions read the full
  `~/.claude/CROSS-PROJECT-REVIEW.md`, not the two short files.

When adding a rule, keep always-needed, high-risk behavior in the resident file;
put details with observable triggers in the matching on-demand file. Installation
and mechanism notes belong in this README, not in agent rules.

## Compact handoff

This section is about Claude Code; [Codex](#codex-opt-in-per-project) saves and delivers
handoffs in the same place, with the differences listed there.

Project setup installs a managed `# Compact instructions` block in `CLAUDE.md`.
It asks each compact summary to include a structured `交接` section with the
plan, current step, next action, unresolved errors, exact user constraints, and
uncommitted files. The block is refreshed idempotently on setup; the rest of
`CLAUDE.md` remains project-owned. If `CLAUDE.md` is tracked, setup prints an
advisory because the managed block will appear in `git diff`.

On a 1M-context setup, configure a 300k auto-compaction window in
`.claude/settings.local.json` under `env`:

```json
{"env":{"CLAUDE_CODE_AUTO_COMPACT_WINDOW":"300000"}}
```

Use digits: `300k` is interpreted as 100k, not 300k. Longer contexts still make
turns slower; caching saves cost, not time. `/clear` is a user-triggered new-session
boundary; SessionStart injects an eligible pending handoff on `clear` after its
hook output succeeds.

The project PreCompact hook prints that block (read from the current
`CLAUDE.md` on disk, alias comment removed) before each manual or automatic
compaction, and Claude Code appends it to the summary prompt as
`Additional Instructions`. Without it the summarizer often skips `交接` in long
sessions, and a resumed session only sees the `CLAUDE.md` copy saved at its last
compaction. It prints nothing when the project has no managed block or when
`DRSG_COMPACT_HANDOFF=0`. Claude Code also echoes the text after `/compact`.

The project PostCompact hook saves the redacted `compact_summary` from manual
and automatic compaction outside the project tree. It does not read transcript
content or call a model. Records are keyed by the project's real path and stored
under `${XDG_DATA_HOME:-$HOME/.local/share}/drsg/compact-handoffs/<sha256-of-realpath>/`
with directory mode `0700` and file mode `0600`. The default retention is 72
hours and at most 10 records; `DRSG_COMPACT_HANDOFF_TTL_HOURS` changes the age
limit. SessionStart injects pending handoffs on `startup` and `clear` only, and
marks them consumed only after its hook output is successfully produced. It
prioritizes `交接`, links the complete record, and caps injected text at 8,000
characters. A transcript modification-time check can add a stale-work reminder;
transcript contents are not read. This local handoff works without the memory
daemon. Set `DRSG_COMPACT_HANDOFF=0` in the Claude Code environment to disable
saving and injection.

Ownership is recorded as the Claude process PID plus `/proc` start time and its
sorted lane list. `startup`/`clear` first use records from the same process
identity; if none exists, they may take over all eligible exited records whose
lane lists match exactly. Other active owners are represented by a count only;
exited records from other lanes are listed without their summaries. `claude -r`
resumes by the original `session_id`: its record is consumed after successful
SessionStart output but is not injected. Same-session compactions replace the
prior record. The 72-hour TTL applies to every record; the 10-record cleanup
protects active owners and may temporarily exceed the limit if all records are
active.

On Linux, list ownership metadata without printing summary or Event fields:

```bash
python3 - <<'PY'
import glob
import hashlib
import json
import os
import pathlib

project = os.path.realpath(os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd())
base = os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share")
key = hashlib.sha256(project.encode()).hexdigest()
for path in sorted(glob.glob(os.path.join(base, "drsg", "compact-handoffs", key, "*.json"))):
    try:
        record = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
        owner = record.get("owner") if isinstance(record.get("owner"), dict) else {}
        pid, start = owner.get("pid"), owner.get("start")
        lanes = owner.get("lanes") if isinstance(owner.get("lanes"), list) else ["*"]
        status = "unknown"
        if isinstance(pid, int) and isinstance(start, int):
            try:
                rest = pathlib.Path("/proc/%d/stat" % pid).read_text().rsplit(")", 1)[1].split()
                status = ("exited" if int(rest[19]) != start or rest[0] in ("Z", "X") else "active")
            except (OSError, ValueError, IndexError):
                status = "unknown"
        lanes = [lane for lane in lanes if isinstance(lane, str)]
        print("%s\t%s\t%s\t%s\t%s\t%s" % (
            pid if pid is not None else "?", status, ",".join(lanes),
            record.get("created_at", "?"), bool(record.get("consumed")), path))
    except (OSError, ValueError):
        continue
PY
```

To inspect the records for a project, calculate its real-path key and list the
resulting directory; open a JSON record locally if needed (the summary is
redacted, but may still contain project information):

```bash
PROJECT="$(realpath /path/to/project)"
KEY="$(printf %s "$PROJECT" | sha256sum | cut -d' ' -f1)"
ls -la "${XDG_DATA_HOME:-$HOME/.local/share}/drsg/compact-handoffs/$KEY"
```

PostCompact checks only whether each template field has a non-empty value; it
never rewrites the summary. A missing-field or missing-section reminder appears
on the next startup/clear injection. Complete handoffs add no text. Old records,
unmanaged projects, and failed checks are treated as unverified without a warning.
To inspect one record without printing its summary or field values, run:

```bash
python3 - /path/to/one-record.json <<'PY'
import json
import pathlib
import sys

record = json.loads(pathlib.Path(sys.argv[1]).read_text())
check = record.get("handoff_check")
if not check:
    print("unverified")
else:
    for field in check.get("fields", []):
        state = "present" if field.get("present") else "missing"
        print(f"{field['name']}\t{state}")
PY
```

The managed instructions can be disabled or restored for one project without
changing the normal setup flow. The opt-out marker is keyed by the project's
real path under `${XDG_CONFIG_HOME:-$HOME/.config}/drsg/compact-instructions-opt-outs/`;
while opted out, setup and audit leave that project's `CLAUDE.md` untouched.

```bash
/tmp/drsg-harness-kit-*/setup.sh --no-compact-instructions /path/to/project
/tmp/drsg-harness-kit-*/setup.sh --compact-instructions /path/to/project
```

`/clear` still clears the conversation's active context; the handoff is a
separate recovery path on the following startup, not a way to preserve the
cleared context verbatim. Verify manual `/compact` and `/clear` behavior in an
interactive session before relying on the workflow. Automatic compaction and
its PostCompact payload should also be checked on the Claude Code version in
use; do not infer that it fired merely because a session became long.

`--project` also installs a git pre-commit hook in that project that runs
`completeness-guard.py --staged`. A new CLI option, environment variable,
route or config key that no doc mentions is printed as a notice; it blocks
the commit only when the project declares `.completeness.json`. A project
that already has its own pre-commit hook, or sets `core.hooksPath`, is left
alone, and the installer prints the line to chain by hand. Usage and the
declaration file: [tools/README.md](tools/README.md#completeness-guard-completeness-guardpy).


## Superpowers document archive

When `~/.drsg-memory/commit-auth.json` names a reviewer repository (or
`DRSG_MEM_DIR` points to another memory directory), setup points new Superpowers
documents—design specs, implementation plans, reviews and acceptance notes—at
`reviews/<project>/docs/superpowers/` in that repository. It writes a separate
managed block into the project's `CLAUDE.md` and adds exactly that directory to
`permissions.additionalDirectories` in `.claude/settings.local.json`. Without a
reviewer configuration nothing is written; existing documents are not moved. A
basename collision with another known project fails closed; resolve it by
renaming one project directory. `setup.sh --all-projects` checks names against
its project list, and a registry fallback is reported as a warning.

```bash
/tmp/drsg-harness-kit-*/setup.sh --project /path/to/project
/tmp/drsg-harness-kit-*/setup.sh --no-superpowers-docs /path/to/project
/tmp/drsg-harness-kit-*/setup.sh --superpowers-docs /path/to/project
/tmp/drsg-harness-kit-*/setup.sh --all-projects
```

Opting out removes only the managed block and the allow entry whose ownership
is recorded; archived files stay where they are. The fixed project
`PreToolUse` guard remains registered in all states. `install.sh --audit`
checks that registration and matcher, the managed rule and ownership state. It
does not audit `permissions.additionalDirectories`; set that as you need.

Auto-mode command permissions are not a security boundary. The guard is a
best-effort check of visible tool input, not a sandbox or a complete boundary:
an `xargs` pipeline may forward or generate a path indirectly,
a script may write to the reviewer repository from inside its own code, and a
filesystem target may change between checking and use (TOCTOU). It does not
constrain commands run through `!` or processes outside Claude Code. Do not use
this hook as a substitute for reviewing commands or controlling repository
permissions. Its reviewer-path cache is `${XDG_CACHE_HOME:-$HOME/.cache}/drsg/superpowers-docs/reviewer-cache.json`.

## Permission guard (opt-in)

Not installed unless asked for. `--permission-guard DIR` adds ask rules for
`git commit` / `git push` / `gh pr create` and narrow read-only allow rules to
`DIR/.claude/settings.local.json`; `--reviews-dir DIR` teaches the auto-mode
classifier, in `~/.claude/settings.json`, that scripts under DIR may run once
shown in a Write call; `--prune-broad` also removes `Bash(python3 *)`-style
rules from the project file. `--self-commit` leaves the `git commit` ask rules
out (removing ones written earlier) and adds an auto-mode rule that allows a
local commit of the session's own changes; push, PRs, tags and releases still
ask. Use it only if your global `CLAUDE.md` lets unreviewed local commits
through. Neither needs `--project`, the drsg binary or a
running daemon. Details: [tools/README.md](tools/README.md#permission-guard-permission-guardpy).

```bash
/tmp/drsg-harness-kit-*/setup.sh --permission-guard /path/to/project
/tmp/drsg-harness-kit-*/setup.sh --permission-guard /path/to/project --prune-broad \
  --reviews-dir /path/to/workspace/reviews
/tmp/drsg-harness-kit-*/setup.sh --permission-guard /path/to/project \
  --reviews-dir /path/to/workspace/reviews --self-commit
```

## Model picker at startup (opt-in)

The picker runtime is deployed with the tools, but a fresh install leaves it
disabled. Pass `--model-picker` to `setup.sh` to enable it by adding one line to
`~/.bashrc`, which sources `~/.drsg-memory/tools/claude-model-picker.sh`. In a
new shell, run `claude` to choose a model before the session starts. Unless
`CLAUDE_PICK_MODELS` supplies a non-empty list, `tools/claude-model-discovery.py`
fetches the configured gateway's live model list once per run, with a 2-second
active execution budget excluding the confirmation wait. It does not read or
write Claude Code's gateway model cache. Labels show the gateway-declared input
limit from `max_input_tokens`; this is not an independent maximum total-context
window. Missing or invalid capacity is shown as unknown, not zero, and the model
remains selectable. A bare ID receives `[1m]` only when the valid input limit is
at least 1,000,000; that route ID, not the display label, is passed as
`--model <choice>`. If discovery fails, the picker uses the static menu `opus
sonnet haiku fable`. Answer with a number, or type any model name or full id;
Enter alone keeps the `model` from settings.json; Ctrl+C starts nothing.

```bash
claude  # choose a model before starting the session
```

The same function can also offer a project-specific Event-lane menu after the
model menu. Its local runtime helper is `claude-lane-picker.py`. The menu
is off unless the current working directory has `.drsg/lanes` at its project
root; create the file with one lane name per line to opt in. The picker does not
search parent directories. Names are validated against
`[A-Za-z0-9._-]+`; existing `lease.<lane>.json` files are also listed. An empty
file enables the menu while keeping Enter mapped to the default lane. The menu
shows live owners and asks before selecting a lane they hold. It is advisory:
lease state may change between the prompt and Claude's startup. It reads local
lease files only, does not take a lease, and does not query the daemon.

```text
Event lane for this session (Enter = default lane, Ctrl+C = cancel):
  1) alpha（空闲可用）
> 1
```

Set `CLAUDE_PICK_LANES=0` to skip this menu once. The lane menu is independent
of `CLAUDE_PICK_MODEL=0`, which skips only the model menu. A parent shell that
already defines `DRSG_EVENT_LANES` (including an empty value) suppresses the
lane menu and passes that value through unchanged. The exception is a value
inherited together with `CLAUDECODE`, which Claude Code exports to its children:
it came from another Claude session (for example a tmux server started from its
Bash tool), so the picker prints `Ignoring DRSG_EVENT_LANES=…`, shows the lane
menu and does not pass that value on; run `unset CLAUDECODE` first to pin a
lane by hand in such a shell. Choosing Enter leaves
`DRSG_EVENT_LANES` unset for the child; choosing names passes them only to that
Claude process. To configure a lane without prompting, set it manually, for
example `DRSG_EVENT_LANES=alpha,beta claude --resume`. On resume, choosing a different lane shows the current lane and invalidates the previous declaration on the first visible prompt.

Discovery resolves `ANTHROPIC_BASE_URL`, `ANTHROPIC_API_KEY`, and
`ANTHROPIC_AUTH_TOKEN` from the process environment, then merges `env` values
from `$CLAUDE_CONFIG_DIR/settings.json` (default `~/.claude/settings.json`),
the current directory's `.claude/settings.json`, and its
`.claude/settings.local.json` in that order (later values win). Start from the
project directory; parent directories are not searched. A non-empty API key
is sent only as `x-api-key`; otherwise a non-empty auth token is sent only as
Bearer. These explicit credentials take precedence over `apiKeyHelper`.

When neither is available, the picker can use `apiKeyHelper` from those settings
files, with project-local overriding project and user. Before each execution,
it names the source scope and asks `Run it once for this model query? [y/N]`.
Only a single `y` or `Y` permits this one query; no approval or credential is
saved. Review the settings first: this executes a `/bin/sh` command with your
permissions, current directory and merged environment, not a sandbox and not
Claude Code's workspace-trust gate. The command and its output are hidden.
The helper has no stdin and gets at most 1 second within the query's shared
2-second machine budget; waiting for your confirmation is excluded. Output is
limited to 4096 bytes, must be a non-empty printable ASCII token without spaces
or embedded newlines (one trailing LF/CRLF is allowed), and is sent as both
`x-api-key` and Bearer. Ordinary background processes in the helper's process
group are cleaned up; deliberately detached processes are not sandboxed.

Declining, invalid helper configuration/output, helper failure or timeout uses
the static menu without an anonymous retry. You can still type a model ID.
Noninteractive discovery never runs a helper. Discovery does not follow HTTP
redirects and does not use Claude Code OAuth credentials. Ctrl+C cancels startup.
The picker does not implement every Claude Code settings/policy/refresh rule.

```bash
claude  # from the project root; answer y or n when helper permission is requested
CLAUDE_PICK_MODELS='opus sonnet' claude  # skip live discovery and the helper
```

For example, answer `y`, then the model number, to query once; answer `n`, then
type a full model ID at the static menu, to avoid running the helper. A helper
that requires interactive login or takes longer than 1 second will fall back.

```bash
/tmp/drsg-harness-kit-*/setup.sh --model-picker  # explicitly enable during install/update
~/.drsg-memory/tools/claude-model-picker-config.sh enable  # enable independently
~/.drsg-memory/tools/claude-model-picker-config.sh disable # disable independently
cd /path/to/project      # start in the directory containing .claude/settings.local.json
claude --resume           # discover gateway models, then show the session picker
CLAUDE_PICK_MODEL=0 claude # skip the model menu once
CLAUDE_PICK_MODELS="opus fable" claude   # use a manual list instead
```

Running `setup.sh` without `--model-picker` does not change an existing choice.
Enabling or disabling changes `~/.bashrc`; open a new shell for it to take effect.

### Lane in the status line

Off by default. It shows the lane the hooks and the to-do poller use, in the
Claude Code status line and, where a project uses Codex, in
[Codex's](#codex-opt-in-per-project):

| Label | Meaning |
|---|---|
| `lane:default`, `lane:a`, `lane:a,b` | foreground session (names sorted, duplicates and unusable names dropped) |
| `lane(bg):a`, `lane(bg):default` | background session: declared with `DRSG_BG_LANES`, or not declared |
| `lane(bg?):default` | background session whose `DRSG_BG_LANES` cannot be told apart or used; the SessionStart line says why |
| `lane:只读` | Codex only: a session that does not receive Events |
| `lane:?` | the lane could not be worked out |

```bash
/tmp/drsg-harness-kit-*/setup.sh --lane-statusline    # enable during install/update
~/.drsg-memory/tools/lane-statusline-config.sh enable   # enable independently
~/.drsg-memory/tools/lane-statusline-config.sh disable  # remove what the kit added
```

`setup.sh` without `--lane-statusline` also upgrades a status line that an earlier
version of the kit wrote, and says so; `enable` does the same by hand. Before
downgrading the kit, run `disable`: an older version does not recognize the new
command.

With a plain claude-hud `statusLine` it appends `--extra-cmd` and sets
`CLAUDE_HUD_ALLOW_EXTRA_CMD=1`, which lets the HUD run that shell command on every
refresh. With no `statusLine` it writes one that prints only the lane. Any other
status line, an existing `--extra-cmd`, or a compound command is left unchanged and
the command exits 1. Reinstalling the HUD status line may drop the lane; run
`enable` again. The value is the declared lane, not proof of a held
lease. `install.sh --audit` does not check `statusLine`.

Neither menu appears when stdin or stdout is not a terminal, for `-p`/`--print`,
`--help` or `--version`, or for a subcommand (`claude mcp …`, `claude attach …`).
An explicit `--model` skips only the model menu; a configured project lane menu
can still appear. It is a shell function, not a wrapper
process, so the poller still finds the Claude Code process it ties its lease
to. bash only. `CLAUDE_PICK_FORCE_TTY=1` is for tests: it treats stdin and
stdout as a terminal.

## Codex (opt-in, per project)

Codex sessions get the same memory, Event list, code graph and guards. `setup.sh` always sets a project up for Claude Code; other agents only when you name them:

```bash
./setup.sh --project /path/to/project              # Claude Code only
./setup.sh --project /path/to/project --codex      # Codex too; safe to repeat
./setup.sh --project /path/to/project --no-codex   # turn Codex off; the last project also removes the user-level parts
```

An agent stays on until you turn it off: later runs of `--project` or `--all-projects` update it without the option. The run ends with a line that lists the project's agents.

Then open a new terminal, start `codex` in the project once, choose to trust the 9 hooks it lists, and send a first message (`hi` is enough). Most later kit upgrades do not ask again, because the hook command stays the same and only the scripts behind it change. If you turned Codex on when there were fewer, trust the new ones once: with 3 the session is not woken for Events, with 8 the [script check](#reviewed-scripts-only-ego-script-guardpy) is missing. **Without that step `codex exec` runs with no guards and says nothing.** `install.sh --audit` asks Codex which hooks it trusts, and reports missing settings; a hook that an upgrade changed has to be trusted again, and `setup.sh` names it, too:

```bash
~/.drsg-memory/tools/install.sh --audit
```

In the project only `AGENTS.md` is written; the rest is under your home directory: `~/.codex/hooks.json`, a few marked entries in `~/.codex/config.toml` (three MCP servers and the instruction file size), a marked block in `~/.codex/AGENTS.md`, the rule files that block names in `~/.codex/drsg/`, `~/.codex/rules/drsg.rules`, two links in `~/.agents/skills/`, one line at the end of `~/.bashrc`, and the project list `~/.drsg-memory/codex.json`. Your other settings stay as they are, and an entry you defined yourself is kept and reported. The memory token is not copied into the Codex configuration.

| | Claude Code | Codex |
|---|---|---|
| Memory briefing and recall | yes | yes |
| Events, event lanes | receives, is woken, closes, takes over | the same in a session started by typing `codex` in a bash terminal; otherwise sees, posts and replies only |
| Commit, push or `gh pr create` that you asked for | the permission mode decides: auto mode checks it without a dialog, otherwise you are asked | the same: “Approve for me” checks it without a dialog, “Ask for approval” asks you; switch with `/permissions` |
| Commit on a review verdict | with the exception in your `~/.claude/CLAUDE.md` | with the same exception in your `~/.codex/AGENTS.md`, in a session that receives Events |
| `git -C dir commit` | runs | runs, as `cd dir && git commit` |
| A commit with variables, redirections or a subshell | the permission mode decides | denied, with the spelling that works, because Codex's rules cannot see it |
| Project instructions | `CLAUDE.md` | `AGENTS.md`; the kit writes the same rules to both |
| Code-graph daemon started with the session when it is down | yes, after `codegraph.sh install` | yes, in a repository that has a code graph |
| Event lane in the status line | with `--lane-statusline` | the same |
| Compact handoff | written by the model, for the next session | collected by the kit from the session record, for the same session and the next one |
| Files, commands and failures of a session kept in memory | yes | yes |
| Reminders before stopping: a tool call written as text, waiting for the reviewer without asking | yes | yes |
| `agent-efficiency-retro` | yes | yes, with `--agent codex` |
| Model menu | yes | no |

- Type `codex` in the project as usual; the session can receive Events right away:

  ```bash
  codex                              # with .drsg/lanes in the project: the lane menu first, as with claude
  codex resume --last                # also `codex resume <id>` and `codex fork …`
  DRSG_EVENT_LANES=alpha,beta codex  # these lanes, no menu
  CODEX_PICK_LANES=0 codex           # no menu once
  command codex                      # Codex as it is: Events read-only
  ```

  `~/.bashrc` defines `codex` as a shell function that adds `--no-daemon` and, when you gave no prompt, the opening line `接待办（由 kit 自动发送）`. A hook stops that line and shows which lane the session has; no model is called. Events that were already waiting are then handled. After choosing from the list of `codex resume`, or with `--image`, send a first message yourself. Subcommands such as `codex exec`, starts without a terminal, `--worktree`, `--cloud`, `--remote` and other directories run as typed. bash only. To do without the function, put a `#` in front of its line in `~/.bashrc`; `setup.sh` leaves it that way.

  An idle session starts on a new Event within about 70 seconds, a busy one after its current turn. Claude Code and Codex sessions share the lanes: each lane has one owner, and when it exits another session takes over. Such a session ends with its terminal. Sessions in Codex's shared background process (editor extensions, `codex agents`, `command codex`) stay read-only, because there the lanes of several sessions mix and work goes on after the terminal is closed.
- The message that wakes a session, `【待办轮询】…`, shows up as if you had sent it. It is a fixed text from the kit that says it is no permission from you; the Events come next to it. When nothing is left to do, a hook stops it and no model is called.
- A session that starts with that message is listed in `codex resume` as `sending project：Event summary`. A session you started or named yourself keeps its title. The open window shows the new name only after you resume the session.
- The Event lane in the bottom line is off by default:

  ```bash
  ./setup.sh --lane-statusline                                    # Claude Code, and Codex when a project uses it
  python3 ~/.drsg-memory/tools/codex_config.py statusline on      # Codex only
  python3 ~/.drsg-memory/tools/codex_config.py statusline off
  ```

  It takes effect in the next session, in every directory. The kit then draws the whole line: model, directory, session name, context used, and the lane in projects that use the kit. A session that only sees Events shows `lane:只读`. If you chose another provider in `/statusline`, that one stays; to go back for good, use `statusline off`.
- After a compaction, `/compact` or automatic, the session gets a handoff at its next step: branch and HEAD, uncommitted files, open Events, the plan list if the model keeps one (Codex gives OpenAI models no tool for it), commands that failed and did not work later, documents it used, your latest messages word for word, and the last two replies. If you leave instead, the next session in the project gets it, whether Codex or Claude Code, under the same rules as in [Compact handoff](#compact-handoff). Codex encrypts its own summary and takes no extra instructions for it, so the kit collects facts without calling a model: why something was decided may be missing. Handoffs of sessions that only see Events go to sessions of that kind. `DRSG_COMPACT_HANDOFF=0 codex` turns it off.
- `agent-efficiency-retro` also reads Codex sessions. Ask Codex why a session was slow, or run it yourself; the path is the project's, and sessions started in its subdirectories count too:

  ```bash
  python3 ~/.claude/skills/agent-efficiency-retro/retro.py --agent codex --project /path/to/project --since 2026-12-27T00:00:00Z
  ```

- With several conversations in one Codex window (`/new`, `/fork`, `/resume`), the one you last wrote to handles the Events. Until your first message there, the previous one still does, in the background.
- In a repository that is not on the list, only the credential file guard and the commit check run. Its own `.drsg/env` and `.claude/hooks/` are ignored.
- The user-level rules are the ones Claude Code gets, worded for Codex: its tool names and its paths. The two sets do not refer to each other, and each `setup.sh` run updates both.
- The project's `AGENTS.md` gets the blocks `CLAUDE.md` has: Events, compact handoff, archive paths and code graph, each between markers. Text outside them is yours and stays. A new file is kept out of git (`.git/info/exclude`) when `CLAUDE.md` is ignored; in a tracked file the blocks show up in `git diff`. `--no-compact-instructions` and `--no-superpowers-docs` apply to both files; in `AGENTS.md` the first one takes out the Event block too.
- If `CLAUDE.md` contains `@AGENTS.md`, keep it. The kit then writes nothing into `AGENTS.md`, because Claude Code would read both sets; Codex gets the same blocks at the start of a session, after `/clear` and after a compaction. A session you resume keeps the ones it started with.
- If `CLAUDE.md` and `AGENTS.md` are one file, the project rules are not written and `--codex` says why. Make `AGENTS.md` a file of its own and run `--codex` again.
- Your own text in `~/.claude/CLAUDE.md` and in a project's `CLAUDE.md` is not copied. Put what Codex should follow in `~/.codex/AGENTS.md`, outside the marked block.
- To let Codex commit once when the configured reviewer authorizes a tree, copy the commit exception from your `~/.claude/CLAUDE.md` (its text is under [Cross-project review](#cross-project-review-and-acceptance-optional)) into `~/.codex/AGENTS.md`, outside the marked block, together with any rule of yours about the commit identity. The kit never copies it. Without it a session only tells you about the authorization. The reviewer is the one in `~/.drsg-memory/commit-auth.json`, shared with Claude Code. Codex commits only through the `commit_auth_apply` tool, which checks branch, parent, files and tree and shows no dialog; an authorization without the structured fields is reported to you instead.
- claude-code-router can replace or delete `~/.codex/config.toml` when its Codex profile is turned off. Trust records and MCP servers go with it: run `--codex` again and trust the hooks again.

### An endpoint of your own in Codex

To use Codex with a gateway or another provider, give it the address up to `/v1`:

```bash
~/.drsg-memory/tools/codex-endpoint.py set http://127.0.0.1:3458/v1   # asks for the API key, without showing it
~/.drsg-memory/tools/codex-endpoint.py set https://gateway.example/v1 --model NAME   # the model to begin with
~/.drsg-memory/tools/codex-endpoint.py set http://gateway.example:3458/v1 --plain-http      # another machine in a network you trust
~/.drsg-memory/tools/codex-endpoint.py status                         # which endpoint, does it answer, how many models
~/.drsg-memory/tools/codex-endpoint.py models                         # after the endpoint got other models, or Codex an update
~/.drsg-memory/tools/codex-endpoint.py off                            # back to the settings from before
```

Restart Codex afterwards; its background server stops with `codex app-server daemon stop`. `/model` then lists every model of the endpoint. `set --model NAME` chooses the one to begin with, and is needed when the endpoint has no list at `/v1/models`. Address and key are tried first: when something is wrong, the command says what, and nothing is changed.

- The endpoint has to offer the Responses API. There is one such endpoint at a time, for all projects, and `setup.sh` never sets one.
- The key is in `~/.codex/drsg-endpoint/api.key`, which only you can read. Codex reads it from there, so no environment variable is needed. `config.toml` gets three lines at the top and two marked tables; the rest stays, also a provider you wrote yourself.
- A model whose size the endpoint does not tell is taken for 200,000 tokens, and the command names it. Correct `context_window` and `max_context_window` in `~/.codex/drsg-endpoint/models.json`; later runs keep that. A model Codex does not know gets the settings of one it knows, so the reasoning levels offered may not fit.
- With a system proxy, Codex asks the proxy even for an endpoint on this machine, and hangs. `set` and `status` say so; add `127.0.0.1,localhost` to `no_proxy`.
- Plain `http` to another machine is refused, because the key would be readable on the way. Inside a network you trust, add `--plain-http`.
- When claude-code-router manages `config.toml` itself, turn off its Codex profile first.

## dsh (opt-in, per project)

[dsh](https://github.com/deepseek-ai/deepseek-harness) (deepseek-harness) is DeepSeek's own agent, a developer preview. The kit supports its web page, `dsh web`, and `dsh headless`. A session gets the memory, the code graph, the kit's guards and its rules, and in `dsh web` it receives Events.

It needs Node 24.22.3 or later in 24, or 26.13.1 or later, and dsh itself. The kit was tested with 0.3.0-rc.5; another version is reported by the audit, not refused:

```bash
npm install -g @deepseek-ai/dsh@0.3.0-rc.5
./setup.sh --project /path/to/project --dsh      # together with --codex if you like
cd /path/to/project && dsh web
```

Turn it off with `./setup.sh --project /path/to/project --no-dsh`; the last project removes everything. `~/.drsg-memory/tools/install.sh --audit` shows whether it is current.

- At the start of a session it gets the memory briefing and the list of open Events, and a prompt recalls related memories, as in Claude Code.
- A session of `dsh web` receives Events: an idle one starts on a new Event within about 70 seconds, a busy one after its current turn. Claude Code, Codex and dsh sessions share the lanes, and each lane has one owner. Among the sessions of one `dsh web` with the same directory and lanes it is the one opened first; when you archive it, or `dsh web` ends, another one takes over. To move the work yourself, tell a session to take the Events over.
- This goes on after you close the browser, until `dsh web` ends. Opening an old session to read it can also start it on Events that were waiting. `dsh headless` and sub-agents receive none.
- With `.drsg/lanes` in the project (one [lane name](#model-picker-at-startup-opt-in) per line) a new session first asks which Event lanes it takes, like the menu of `claude` and `codex`:

  ```bash
  printf 'alpha\nbeta\n' > .drsg/lanes     # turns the question on
  dsh web                                  # each new session asks
  DRSG_EVENT_LANES=alpha,beta dsh web      # these lanes for all sessions, no question
  ```

  Choose one or more, or type new names. Skip means the default lane. Close the question and the session works without Events; it asks again the next time you open the session. The choice is kept when you open the session again or restart `dsh web`; type `/lane` in the session to change it.
- The page shows the lane next to the session's title, once the session has its first message: `lane:alpha`, `lane:default`, `lane:alpha（排队）` while another session has that lane and this one waits, or `不接 Event` for a session without Events.
- `/compact` and automatic compaction work as in Claude Code: dsh's summary is asked for the kit's handoff section as well, the session gets its briefing again with your next message, and the next session of the project, of any of the three agents, starts with that summary. While the compacted session is open, a new one is only told that a handoff exists; archive the session or end `dsh web` to pass it on. `DRSG_COMPACT_HANDOFF=0` turns the handoff off.
- Before a turn ends, the kit adds its two reminders as in Claude Code: the model wrote a tool call as text, or it waits for the reviewer without having asked. Each turn gets at most one, and it takes one more step of the model.
- A session that began with an Event is named after it, `sender: summary` with the first 40 characters of the summary. A name that is there already stays.
- When a session is archived or `dsh web` ends, its files, commands and tool failures are written to the memory, as at the end of a Claude Code session. The retrospective reads dsh's records, too:

  ```bash
  python3 ~/.claude/skills/agent-efficiency-retro/retro.py --agent dsh --project /path/to/project --since 2026-12-28T00:00:00Z
  ```

- To let dsh commit once when the configured reviewer authorizes a tree, copy the commit exception from your `~/.claude/CLAUDE.md` (its text is under [Cross-project review](#cross-project-review-and-acceptance-optional)) into `~/.dsh/AGENTS.md`, outside the marked block, together with any rule of yours about the commit identity. The kit never copies it.
- Before a tool runs, the same guards as in Claude Code refuse reads of credential files, secrets in a command, and writes to a reviewer's repository outside its archive.
- Before `git commit`, `git push`, `gh pr create` and a `graph_cypher` query, what happens depends on the session's permission mode:

  | Session | What happens |
  |---|---|
  | `dsh web`, default mode | dsh asks you |
  | Auto review | its reviewer decides; the kit does not ask again. The kit's own Event tools (send, reply, close, the authorized commit) run without the reviewer, which would stop each of them for want of your words. While the session works on an Event and you have not written since, dsh asks you |
  | Full access | it runs |
  | A sub-agent of a default session | refused; the main session is told to run it |
  | `dsh headless`, default mode | refused, because nobody can be asked |

- Rules: the shared ones go into a marked block in `~/.dsh/AGENTS.md` and the files it names in `~/.dsh/drsg/`; your own text in that file stays. The project's `AGENTS.md` gets the same blocks as for [Codex](#codex-opt-in-per-project), one set for both, and keeps them until both are turned off. If `CLAUDE.md` contains `@AGENTS.md`, keep it: nothing is written, and the plugin adds the blocks to the session instead.
- dsh then reads `AGENTS.md` and `AGENTS.local.md`, no longer `CLAUDE.md`. This holds for every directory you open in dsh, so put what dsh should follow in a project without `AGENTS.md` into such a file.
- The guards know the tools dsh gives a session by default. Terminals, `run_code` and other tools you add yourself are not checked.
- The tools `drsg` (memory) and `codegraph` are there in every directory; what the kit adds to a session, and its guards, are limited to the projects you turned on.
- The kit writes one marked block at the top of `~/.dsh/cordis.patch.yml`, links its skills into `~/.agents/skills/`, writes the rules described above, and lists the projects in `~/.drsg-memory/dsh.json`. Your own entries in that file stay as they are and win over the kit's. With `DSH_HOME` set, as dsh itself does, the files go there instead of `~/.dsh`. The memory token is not copied into any dsh file.
- When something of the kit fails, dsh goes on without it and `~/.drsg-memory/logs/dsh.log` gets one line. If it was a guard, a command with `git` or `gh` in it is treated like a commit.
- With DeepSeek's own API, dsh by default also uploads complete session logs, which include the memories and Events shown in them. Switch it off under Settings → General → Data management.

## Antigravity (opt-in, per project)

The kit supports the terminal version of Google Antigravity, `agy`. A session gets the memory, the code graph, the kit's guards and its rules. It can send and answer Events, and an open window is woken for new ones.

It needs `agy`, signed in. The kit was tested with 1.6.7; another version is reported by the audit, not refused:

```bash
./setup.sh --project /path/to/project --antigravity      # together with --codex or --dsh if you like
cd /path/to/project && agy
```

Turn it off with `./setup.sh --project /path/to/project --no-antigravity`; the last project removes everything. `~/.drsg-memory/tools/install.sh --audit` shows whether it is current.

- At the start of a session it gets the memory briefing and the list of open Events, and a prompt recalls related memories, as in Claude Code. A session you continue with `agy -c` or `agy -r`, and one that was compacted, gets the briefing again.
- The window of `agy` shows nothing a hook says to you. So the model begins its answer with what you should know, such as open Events; not with `agy -p`, whose output stays clean.
- After a compaction the session gets a handoff that the kit makes from its record: the documents it worked with, errors that were not solved, your last messages, its last two answers. When the window is closed, the next session of the same lane gets it, also one of Claude Code or Codex. If you close the window right after the compaction, the handoff is made then: at once for a window that receives Events, for others when the next session begins, so the one after that gets it.
- To have the sessions of a project compacted earlier, write the limit into its `.drsg/agy-compact`. It is what `CLAUDE_CODE_AUTO_COMPACT_WINDOW` is for Claude Code:

  ```bash
  cd /path/to/project
  echo 300000 > .drsg/agy-compact                # back to agy's default: rm .drsg/agy-compact
  AGY_CLI_AUTO_COMPACT_OVERRIDE=200000 agy       # this start only; it wins over the file
  ```

  Write one number of tokens, `300000` or `300K`, at least 50000: with much less, `agy`'s own instructions may not fit and every message fails. For anything else the start prints one line and `agy` keeps its default. It holds from the next start, for `agy -p` too, when `agy` is started through the shell function below; `command agy` does not read it. `/context` in the window should say `Auto-compact at 300.0k tokens (overridden by …)`; `agy` ignores a number above what the model can hold, without a word, and says `server default` there. The context in the status line counts against this limit. Without the file `agy`'s default applies, 512k for Gemini Helium (1.6.7).
- When the model stops, the kit makes it go on once in the cases it does so in Claude Code: a tool call written as text, or help from the reviewer that it speaks of but did not ask for.
- When a window is closed, what its sessions did — files, commands, tool failures — is written to the memory, as at the end of a Claude Code session. A window that receives Events does it at once, any other when the next session begins. The retrospective reads agy's records, too:

  ```bash
  python3 ~/.claude/skills/agent-efficiency-retro/retro.py --agent antigravity --project /path/to/project
  ```
- Before a tool runs, the guards of Claude Code refuse to read credential files, to run a command with a secret in it, and to write into the reviewer's repository outside its archive. The first two hold in every directory, the third in the projects you turned on. What a script of `run_workflow` does is not checked.
- `git commit`, `git push`, `gh pr create` and `graph_cypher` queries ask you first, in every directory and for sub-agents too:

  | Session | Result |
  |---|---|
  | `agy` | asks you, even when you allowed all commands |
  | `agy -p` | refused, and the run ends there |
  | `--dangerously-skip-permissions` | runs |

- For Events every session has the tools `event_list`, `event_post`, `event_reply` and `event_fetch`; tell it “send this to project X”. A sub-agent can only read them.
- To receive Events, open a new shell after setup and start the window as usual. In a terminal that was open before setup, run `source ~/.bashrc` first; otherwise it starts the plain `agy`, which can only read Events. `type agy` should print `agy is a function`:

  ```bash
  cd /path/to/project
  agy                                # asks for the Event lane when .drsg/lanes exists
  agy -c                             # the same for the last session
  DRSG_EVENT_LANES=api agy           # a lane without the menu
  AGY_PICK_LANES=0 agy               # no menu once
  AGY_WAIT=1 agy                     # receives Events at once; calls the model
  command agy                        # agy as it is: Events read-only
  ```

  `~/.bashrc` defines `agy` as a shell function that adds `--no-server`, the directory, the lane and the usage in the status line, and, when you gave no prompt, the opening line `kit-opening`: the hooks of `agy` begin with the first message. A hook stops that line and shows the lane and the open Events; no model is called. A status line of your own, or `--settings` on the command line, is left as it is; none of the three is shown then. `agy -p`, subcommands such as `agy mcp`, `--hub`, `--server`, `--remote-agent` and other directories run as you typed them. Comment the line in `~/.bashrc` out to turn the function off; then start with `agy --no-server` and send a first message yourself.

  The status line is `my-project · lane:default · 上下文 50% (200k/400k) · 5小时剩 99%(4h) · 周剩 78%(5d)`: the name of the current directory, the lane, the context, the quotas. The context is what is **used**: the percentage, and in brackets the tokens used and the size at which it is compacted, known after the first answer. The quotas are what is **left** of the 5-hour and the weekly quota of the model, and the time until each is reset. They appear a few seconds after the start. `/usage` shows every quota. To choose for yourself, use **Usage Indicators** in `/config`; once `usageIndicators` is in `~/.gemini/antigravity-cli/settings.json`, the kit leaves it alone, and `[]` shows none. With `context` or `quota` among them the line keeps that part, from the next start; `agy` then also draws `ctx 50%` above the line, or, after the model, the quota with the least left.

  The window begins to receive Events with your first message. Until then it does not hold the lane, so another window can work in it, and new Events wait. This is because an idle `agy` can only be woken by the end of a background command, and only the model can start one. For a window that should work without you, start it with `AGY_WAIT=1 agy`: the model then answers the opening line in a sentence or two and the window receives Events at once.

  After that, an idle session begins a turn by itself when an Event arrives; a busy one gets the text at its next step. It closes the Events of its lane with `event_done`. When you use several sessions in one window, the one you last spoke to receives them. Windows on a shared `agy server`, `agy -p`, the desktop app and the IDE only read Events.
- Such a session keeps one background command, `: waits for Events; …`, in its list of tasks. It costs nothing while it waits; its end is what wakes the session, and the model starts it again. If you stop it, the model starts it again at the end of the next turn.
- To let it commit once when the configured reviewer authorizes a tree, copy the commit exception from your `~/.claude/CLAUDE.md` (its text is under [Cross-project review](#cross-project-review-and-acceptance-optional)) into `~/.gemini/AGENTS.md`, outside the kit's block. That commit asks no question: the tool checks reviewer, branch, parent, files and tree. Any other commit still asks.
- In the projects you turned on, these tools, `codegraph` queries and the memory's read-only lookups run without a question. `agy` itself asks before its other MCP tools, such as those that write memories.
- Rules: the shared ones go into a marked block in `~/.gemini/AGENTS.md` and the files it names in `~/.gemini/drsg/`; your own text in that file stays, and the kit leaves `GEMINI.md` alone. The project's `AGENTS.md` gets the blocks [Codex](#codex-opt-in-per-project) gets, one copy for all agents, removed when the last one is off. When `CLAUDE.md` holds `@AGENTS.md`, the session gets those blocks instead of the file.
- `agy` reads `AGENTS.md` and `GEMINI.md`, not `CLAUDE.md`, and only the first 24,000 bytes of each; the audit names a file that is longer.
- The kit adds one hook, `drsg-harness-kit`, to `~/.gemini/config/hooks.json` and the servers `drsg` (memory), `drsg-events` and `codegraph` to `mcp_config.json` beside it. It links its skills into `~/.agents/skills/` and lists the projects in `~/.drsg-memory/antigravity.json`. Everything else in those files stays; a server of yours with the same name wins. The memory token is not copied into any file of Antigravity. The desktop app and the IDE read the same two files; the kit is not tested there.
- When something of the kit fails, `agy` goes on without it and `~/.drsg-memory/logs/antigravity.log` gets one line. If it was a guard, a command with `git` or `gh` in it is asked about.
- In a shell that came in through SSH, `agy` looks for its sign-in in another place. When it says you are not signed in though you are, sign in once in that shell as well.
- The auto mode of `agy` runs commands in a sandbox. Ubuntu 23.10 and later keep programs from making one unless an AppArmor profile allows it; then `agy` offers no auto mode, and `--audit` prints a note. This profile allows it for `agy` alone (the kit does not install it; tried on Ubuntu with `agy` 1.6.7: start `agy` again afterwards, and a session of `agy --mode auto` is woken by Events):

  ```bash
  printf 'abi <abi/4.0>,\ninclude <tunables/global>\n\nprofile agy %s flags=(unconfined) {\n  userns,\n  include if exists <local/agy>\n}\n' \
    "$(readlink -f "$(type -P agy)")" | sudo tee /etc/apparmor.d/agy
  sudo apparmor_parser -r /etc/apparmor.d/agy     # undo: sudo apparmor_parser -R /etc/apparmor.d/agy && sudo rm /etc/apparmor.d/agy
  ```

## Other agents (opencode and any other with MCP)

An agent for which the kit has no hooks can still be the executor. It needs two things:

1. The Event tools, as a stdio MCP server. For opencode 2, `opencode.json` in the project:

```json
{"mcp": {"servers": {"drsg-events": {"type": "local", "command":
  ["python3", "/path/to/home/.drsg-memory/tools/mcp_events.py", "/path/to/project"]}}}}
```

2. Somebody who starts it when an Event arrives. `event-runner.py` waits without a model
   and runs the command once per wake-up, with the text about the new Events as its last
   argument:

```bash
./setup.sh --project /path/to/project
python3 ~/.drsg-memory/tools/event-runner.py /path/to/project -- opencode run --standalone --auto
```

`--standalone` is needed: otherwise a background service answers, which does not know that
it was the runner that called. `--auto` approves what opencode would ask about, and nobody
is there to ask; leave it out and set permissions in `opencode.json` if that is too much.

Such an agent has none of the rest: no guards, no briefing, no recall, no session records.
It is checked with opencode 2.2; Antigravity has [a section of its own](#antigravity-opt-in-per-project).

## Recover the to-do poller after reconnect

When reconnecting to the same Claude session with `-c` / `--resume`, prefer returning to the original process with `tmux attach` when it was started in tmux. Starting a second process for the same session can make both terminals visible. The newer process takes the Event-owner lease only while the older process's poller is still alive and idle; the older process will not automatically take the lease back. The poller waits at least three seconds before waking the model for an Event, giving the host time to attach the hook's stderr.

If the original process is unreachable, a user can explicitly transfer the current project's lease from the `!` shell:

```bash
! python3 ~/.drsg-memory/tools/event-poller.py --take
```

This does not stop or kill the old process and does not poll immediately. A live poller notices the transfer on its next tick; otherwise, a later Stop hook must start it. If the old poller had already exited to wake its model, the still-open Event may be announced and handled twice. Use this explicit override only when that duplicate-work possibility is acceptable. The command identifies the session from this project's poller state files; when `CLAUDE_SESSION_ID` is available it must agree with that identity, and ambiguous or missing PID matches are refused. For tests only, `EVENT_POLL_TEST_MIN_LIFETIME` can shorten the three-second minimum wake delay.

## Cross-project review and acceptance (optional)

The distributed [agent workflow](claude/CROSS-PROJECT-REVIEW.md) supports plan review and implementation acceptance through Events. It is inactive unless you identify a reviewer project in your own global `~/.claude/CLAUDE.md` (or explicitly name one for a task); the kit does not assume a reviewer or write this setting for you:

```text
跨项目审核方：/absolute/path/to/reviewer-project
```

For executor sessions, read only the matching short file: handoffs, design/plan review, acceptance and assistance use `~/.claude/CROSS-PROJECT-EXECUTION.md`; a received commit authorization being prepared for commit uses `~/.claude/CROSS-PROJECT-COMMIT.md`. Reviewer-role and dual-role sessions read the full `~/.claude/CROSS-PROJECT-REVIEW.md`, not the short files. `setup.sh` installs all three files without `@`-importing them. Check that they are present with:

```bash
ls ~/.claude/CROSS-PROJECT-EXECUTION.md ~/.claude/CROSS-PROJECT-COMMIT.md ~/.claude/CROSS-PROJECT-REVIEW.md
```

Use three tiers: for A (core architecture, trust boundaries, or cross-service contracts) the reviewer project decides per task whether to implement it directly or to write the full design, criteria and plan for the executor; B (local features, docs, scripts) is planned and implemented by the executor and reviewed by the reviewer project; C (under 100 lines, one package/module, no A boundary) is handled locally by the project’s main model without a cross-project Event, or directly by the reviewer project when it already has the context. When the reviewer implements in an executor repository, the user confirms each commit and the executor is notified with the commit SHA. When uncertain, move up a tier; if B reaches an A boundary, pause for the reviewer project; after a second failed acceptance, the reviewer project takes the task over.

A dispatch has three layers: criteria, design and execution plan (definitions, the seven-field criteria template and a worked example are in [Criteria, design, plan](docs/en/src/criteria-design-plan.md)). Review the design before the plan and give the verdict on two lines; once acceptance tests are approved the executor does not change them; the reviewer reruns them on the same tree; a `验收不通过：` verdict carries its reason categories in brackets, e.g. `验收不通过：[漏测边界] …`, which `agent-efficiency-retro` counts into a first-pass rate and a reason breakdown. If you want to confirm criteria yourself before they are dispatched, add a line like this to your global `CLAUDE.md` (optional; the kit never writes it):

```text
Show me the criteria (success criteria, edge cases, out of scope) of A and B tasks before dispatching them.
```

### Reviewer assistance

When the next step is blocked on work only the configured reviewer can do—such as a denied command that must not be retried, a change in the reviewer archive, a pending reviewer verdict, or an unresolved starting-tree/ownership question—send a `kind="handoff"` Event before ending the turn. Start its `summary` with `请求协助：`. Include four facts in the body: (1) the blocked step; (2) the exact reviewer action, with the verbatim command or file to change; (3) the full current tree; and (4) the original denial/error text, with secret values redacted. Do not include sensitive file contents or unrelated transcript text. If `event_post` itself is blocked, do not retry or switch tools; ask the user to relay the request in the reviewer session. Exception: once the user explicitly replies with authorization in this session (for example 「可以」), the denied command may be re-run once, unchanged; if it is denied again, stop and do not rephrase it. The subsequent Stop call is allowed by `stop_hook_active`.

The reviewer checks the tree and scope, performs only the requested reviewer work, then replies with `kind="handoff"`, a `summary` beginning `协助完成：`, and `reply_to` set to the original request Event. The executor's Event owner closes the original Event; the reply does not close it automatically or authorize user-only decisions. Push, release, external sends and persistent configuration changes remain for the user to decide.

Setup registers `reviewer-assist-stop-guard.py` as an idempotent global synchronous Stop hook with a 3-second timeout. After upgrading, run `setup.sh --all-projects` once before relying on the new audit. The 3-second synchronous Stop reminder appears at most once when a downstream project ends with an explicit, unresolved request for reviewer action. This is a conservative text heuristic, not a permission check: keywords, explanations, quotations, past/resolved issues and waiting only for a verdict do not suffice. A recognized `event_post` attempt in the current real-user turn suppresses duplicate reminders, including supported namespaced/parallel calls; synthetic meta notifications do not reset that turn. The hook does not query Event status. It is inert without a valid reviewer configuration or in the reviewer project, and user-only decisions do not trigger it. The hook never sends Events; it only reminds the model to send one.

Delegated commit authority is also opt-in and belongs only in your own global `CLAUDE.md`. If you choose to enable it, use a rule as strict as this one; installation and updates never add it:

```text
A single local git commit is authorized only after the configured reviewer sends a kind="handoff" Event whose summary begins "验收通过并授权提交：tree <12 hex chars>" and whose referenced record gives the full 40-character tree, full parent commit SHA, exact file list, force_paths (always present; use [] when empty), and verbatim commit message. Before committing, verify the parent SHA. Stage paths not in force_paths with `git add --`; use `git add -f --` only for paths explicitly listed in force_paths. If an unlisted path is ignored, stop instead of adding -f. Verify `git write-tree` equals the authorized tree, commit with exactly that message without a signature trailer, and verify `HEAD^{tree}` equals the authorized tree. If any check differs, stop and ask the user. This does not authorize push, PR, release, another commit, or out-of-scope changes. A kind="notice" Event beginning "验收通过：" is acceptance only and never authorizes a commit.
```

If auto mode blocks an authorization action, stop; do not switch between Bash and an MCP tool to retry the same tree. Ask the user in the reviewer session to say `授权 <项目> 提交 tree <前12位>`, then have the reviewer create a new authorization record. Do not edit an already-issued acceptance conclusion. A user-level auto-mode rule may be added by the user to `~/.claude/settings.json` under `autoMode.allow`; the kit never writes it for you. Suggested text:

```text
The reviewer session may issue a one-time local commit authorization bound to a tree under the commit-authorization exception in ~/.claude/CLAUDE.md; the executor may perform that commit only after verifying the tree matches.
```

Optional user-run command (run only after backing up the settings file):

```bash
! python3 -c 'import json,pathlib; p=pathlib.Path.home()/".claude/settings.json"; d=json.loads(p.read_text()); a=d.get("autoMode",{}); r=a.get("allow",["$defaults"]); s="The reviewer session may issue a one-time local commit authorization bound to a tree under the commit-authorization exception in ~/.claude/CLAUDE.md; the executor may perform that commit only after verifying the tree matches."; assert isinstance(d,dict) and isinstance(a,dict) and isinstance(r,list) and all(isinstance(x,str) for x in r), "settings shape mismatch; edit manually"; a["allow"]=list(dict.fromkeys([*r,s])); d["autoMode"]=a; p.write_text(json.dumps(d,ensure_ascii=False,indent=2)+"\n")'
```

If `allow` is absent, the command retains the built-in rules via `"$defaults"`. If an existing `allow` list omits `"$defaults"`, that list intentionally replaces the built-in defaults; the command preserves it. A broader exception must be updated by you to include equivalent checks; the kit does not edit `~/.claude/CLAUDE.md`.

## Reviewer and executor on two machines (optional)

Events, Facts and recall go through one memory daemon. The machine that runs it is
the *hub*; another machine joins through an SSH tunnel, so nothing listens on the
network. Either side can be the hub.

One command sets up a machine that joins. Before it, on that machine: `ssh hub` works
without a password (`hub` is the SSH name of the other machine), the agents are
installed, and the projects are cloned. Then:

```bash
git clone https://github.com/maidol/drsg-harness-kit.git && cd drsg-harness-kit
./remote-setup.sh --hub hub --name box --codex --antigravity --allow-commits /path/to/project
```

It checks first that everything is in place, names all that is missing at once, and
changes nothing until then. It then opens the tunnel as a service that repairs itself,
joins the memory, sets the projects up, and makes their code graphs and shares them with
the hub. It may ask for your `sudo` password at the start. At the end it lists what only
you can do, such as trusting the hooks in Codex. When a step fails, run the same command
again after repairing it. Run it again also to add a project or an agent:

```bash
./remote-setup.sh --hub hub --dsh /path/to/other /path/to/third   # the name is known by now
./remote-setup.sh --hub hub --name box --again /path/to/project   # this machine was reinstalled
./remote-setup.sh --hub hub --no-graph --diff-only /path/to/app   # no code graph; the code stays here, reviewers get diffs
./remote-setup.sh --check                                         # the state; changes nothing
```

- Claude Code is always set up, the other agents only when you name them.
- **`--allow-commits`** lets agents on this machine commit once when the reviewer authorizes
  it. It takes the reviewer from `~/.drsg-memory/commit-auth.json` on the hub, and copies two
  sections of the hub's `~/.claude/CLAUDE.md`, `## Git 提交身份` and `## 跨项目提交授权例外`,
  into your user rules here, for each agent you named. This happens once: later changes on
  the hub are not copied, and a section that is already here stays as it is.
- The plugins of the code graph are chosen by the files in the repository (Go, Python,
  Rust, TypeScript and JavaScript, SQL, HTML and CSS). Making a graph adds lines to the
  repository's `.gitignore`.
- It leaves alone, and says so: a memory daemon of this machine's own, a tunnel service of
  the same name to somewhere else, and a `commit-auth.json` that names another reviewer.

The same by hand, on the machine that joins:

```bash
ssh -N -L 7700:127.0.0.1:7700 hub &                 # the tunnel; as a service, see below
ssh hub "sed -n 's/^DRSG_TOKEN=//p' ~/.drsg-memory/env" | ./tools/remote.py join box
./setup.sh --project /path/to/project --codex       # or --dsh, --antigravity; no drsg binary needed here
./tools/remote.py status
```

`box` is the name you give this machine; its projects are stored as
`box:/path/to/project`, and that is how the other side addresses them. A machine
that already runs a daemon of its own is refused: its memory would be left behind.

To keep the tunnel up, write `~/.config/systemd/user/drsg-tunnel.service` and run
`systemctl --user enable --now drsg-tunnel`:

```ini
[Unit]
Description=SSH tunnel to the shared memory daemon
[Service]
ExecStart=/usr/bin/ssh -N -o BatchMode=yes -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -L 7700:127.0.0.1:7700 hub
Restart=always
RestartSec=10
[Install]
WantedBy=default.target
```

If only the hub can open connections, run the tunnel there instead:
`ssh -N -R 7700:127.0.0.1:7700 box`.

- **Trust.** There is one token, and it reads and writes the whole memory. Join only
  machines you would give your own account on the hub.
- **While the tunnel is down** a session starts without briefing and Events and says
  so; `setup.sh` and `serve.sh` refuse to start a second daemon.
- An idle session sees a new Event within about a minute (on one machine: seconds).
- **Review without a clone.** The executor's uncommitted code comes with its receipt. When
  the reviewer's machine may have a clone, `event_fetch` adds the candidate to it. When the
  repository has to stay where it is, only the diff is sent, and the reviewer authorizes
  the commit from that. This is so for a repository without a remote; for one with a
  remote, run `git config drsg.candidate diff` in it. The reviewer cannot run the tests
  then and goes by the results in the receipt.
- **Before an authorized commit** `~/.drsg-memory/commit-auth.json` has to hold the same line
  on both machines, and the executor's repository needs a Git identity (`git config
  user.name` and `user.email`). Without the identity the commit fails and the reviewer has to
  authorize it again. For a reviewer on the hub write its path, for one on `box` `box:/path`:

  ```json
  {"reviewer": "/path/to/reviewer"}
  ```

- **When the machine that joined also has a directory at the reviewer's path**, `setup.sh`
  takes it for the reviewer's repository, and sessions write plans and receipts there, where
  the reviewer never sees them. Run `./setup.sh --no-superpowers-docs /path/to/project` for
  the project on that machine: the files then stay in the project, and one that `ref` names
  goes along with the Event.

### A reviewer of this machine's own

A machine that joined can work for a reviewer of its own for a while, with a memory of its
own. In an ordinary terminal on that machine, after closing the agents:

```bash
~/.drsg-memory/tools/remote.py use local --reviewer /path/to/reviewer   # the first time; later just: use local
~/.drsg-memory/tools/remote.py use hub                                  # back to the hub's reviewer and memory
~/.drsg-memory/tools/remote.py status                                   # which one it is now
```

The whole machine switches at once: reviewer, Events, Facts and recall, for all projects and
all agents. Nothing in the projects changes, and no other machine is affected.

- **Both memories are kept**, and nothing is copied between them. The first `use local` makes a
  new, empty one. It needs the drsg binary on this machine (`./install-drsg.sh`), and the
  tunnel as a service (above).
- **Events do not cross.** Those the hub's reviewer sends while you are away are seen after
  `use hub`. When open ones would stay behind, they are listed and you are asked; `--yes`
  answers that.
- **It refuses while agents run here**, and lists them. A background Codex server counts:
  `codex app-server daemon stop`. New sessions use the new side.
- **When a step fails, it goes back** to the side it came from. With `use hub`, that includes a
  tunnel that does not come up.
- On its own side this machine's tunnels are closed, so the hub cannot ask its code graphs.
  `use hub` opens them again. After a restart of the machine, start the memory with
  `~/.drsg-memory/tools/serve.sh start`.
- The reviewer is a project like any other: set it up with `./setup.sh --project DIR`. Addresses
  keep the machine's name, so Events go to `box:/path/to/project` or just `/path/to/project`.

### Continue on the other machine

Compact handoffs, uncommitted changes and the conversation stay on the machine where they
were made; the two machines share Events, Facts and the code you pushed. To go on with the
work on the other one:

1. Commit and push the code, and pull it there.
2. Have the session write its progress to a document and send that with an Event to the
   project on the other machine: `box:/path/to/project` on the one that joined,
   `hub:/path/to/project` on the hub. For example, tell it:

   ```text
   Write your progress to a document: the step you are at, what comes next, errors
   that are not solved, what I asked for. Then send it with event_post to
   box:/path/to/project, kind handoff, with the document in attach.
   ```

3. Open a session of the project on the other machine. It receives the Event, gets the
   document with `event_fetch` and goes on from there.

Uncommitted changes can go along as a `candidate`, but that is for review: the other side
can read and test them, and its working tree does not change.

### Code graph of the other machine

The graph stays next to its repository. How the reviewer reaches it depends on where
the executor is:

| Executor | `repo` in `graph_*` | Recipient of an Event | To set up |
|---|---|---|---|
| on the reviewer's machine | `app` | `/path/to/app` | nothing new |
| on another machine, `box` | `box:app` or `box:/path/to/app` | `box:/path/to/app` | the steps below, on `box` |

`box` opens every connection; the reviewer's machine needs no way in, and `box` needs
no SSH server. This part does need a drsg binary on `box`:

```bash
./setup.sh --repo /path/to/app --bin /path/to/drsg                  # once: build the graph there
~/.drsg-memory/tools/remote.py share-graph /path/to/app --to hub    # prints the tunnel to open
ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -R 127.0.0.1:24817:127.0.0.1:32849 hub
```

`share-graph` sends the graph's address and token over SSH; the token is not shown.
Take the last line from its output, and keep it running as a second service like the
one above, not as part of it: when this tunnel cannot open its port, Events still flow.
Several `-R` fit in one tunnel. The reviewer then asks as usual:

```text
graph_repos
graph_impact  repo=box:app  name=parse  depth=6
```

- **Bare names are local.** `app` never leads to another machine, even when only `box`
  has an `app`.
- **`symbols` of an Event** are checked in the recipient's graph. For symbols of your own
  code pass `plane`: a graph you name is looked for on your machine first, and the
  recipient is told where it is. Without a shared graph,
  or while the tunnel is down, the Event goes out and says that they were not checked.
- **No answer** means that the tunnel or the daemon on `box` is down, and the error says
  so. The reviewer's machine cannot start that daemon: a Claude Code or Codex session that
  starts in the repository does, or `codegraph.sh start --dir /path/to/app` on `box`.
- **Files of a language are missing from the graph** when `box` lacks its plugin. After
  installing it, rebuild, because a running daemon does not read old files again:
  `drsg plugin install ts`, then `~/.drsg-memory/tools/codegraph.sh restart --dir
  /path/to/app --force`. Port and token stay, so there is nothing to share again.
- **Run `share-graph` again** when the daemon moved to another port or has a new token.
  `remote.py drop-graph box:/path/to/app` on the reviewer's machine forgets a graph.
- **Trust.** The reviewer's machine keeps the token of that graph (0600). It can read the
  source the graph covers and change the graph, not the repository.

### Tunnels that repair themselves

systemd starts a tunnel again when its `ssh` exits. It cannot see the other case: `ssh`
runs, the service is `active`, and nothing comes through. For that, run this once on the
machine that opens the tunnels, in an ordinary terminal:

```bash
~/.drsg-memory/tools/tunnel-watch.py install      # a systemd user service; again after updating the kit
~/.drsg-memory/tools/tunnel-watch.py check        # ask through every tunnel now; changes nothing
journalctl --user -u drsg-keep-tunnels            # what it restarted, and why
~/.drsg-memory/tools/tunnel-watch.py uninstall
```

```text
drsg-graph-tunnel.service: nothing listens on port 24817 there
drsg-tunnel.service: works
ERROR: 1 of 2 tunnels do not work
```

Once a minute it sends a request through every user service named `drsg-*tunnel*.service`
that runs `ssh` with `-L` or `-R`, and restarts one that fails twice in a row, so a dead
tunnel is back after about two minutes. While restarting does not help, it tries less
often, down to every five minutes.

- **What it leaves alone:** a tunnel you stopped, one that works but has no server behind
  it (start that daemon instead), and all of them while it cannot log in to the other machine.
- **For `-R`** it logs in to the other machine once a minute and asks from there, so the SSH
  key has to work without a passphrase prompt, as the tunnel's own does.
- **On the machine the tunnels lead to**, let the SSH server drop dead connections.
  Otherwise a lost one keeps its port, and the new tunnel cannot have it. Write
  `/etc/ssh/sshd_config.d/50-client-alive.conf`, then run
  `sudo sshd -t && sudo systemctl reload ssh` (the service is `sshd` on some systems):

  ```text
  ClientAliveInterval 30
  ClientAliveCountMax 3
  ```

## Secrets

`tools/templates/hooks/secret_redact.py` masks secret-shaped values (API keys such as `sk-…`, GitHub and Slack tokens, AWS access keys, JWTs, private-key blocks, `Bearer …` and `Authorization: Basic|Token …`, URL passwords, presigned-URL signatures and access key ids, and `password=` / `token=` / `api_key=` style assignments) at the three places text leaves a session, and keeps it out of commands and settings in the first place:

- **L3 digest** masks the transcript tail before `digest.run` sends it to the LLM provider; if the redactor is missing, nothing is sent.
- **SessionEnd** masks each Bash command before keeping its first 40 characters in `commands_run`; if the redactor is missing, no commands are kept.
- **`event.py post` / `event_post`** refuses a to-do whose summary or ref carries one; if the redactor is missing, every post is refused.
- **PreToolUse** denies a Bash command that carries one. A command's text is kept in the transcript, and choosing "don't ask again" stores the whole command in `permissions.allow`, so the value would outlive the command. The reason names the kinds only. Put the value in a 0600 env file and refer to it as a variable:

  ```text
  This command carries a plaintext secret (kinds: bearer). ... Put the value in a 0600 env file, load it with `set -a; . <file>; set +a`, and refer to it as $VAR.
  ```

  ```bash
  set -a; . ~/.config/secrets/ccr.env; set +a
  curl -H "Authorization: Bearer $CCR_KEY" http://127.0.0.1:3456/v1/models
  ```

- **SessionStart** warns in the terminal (never in model context) when the project's `.claude/settings.local.json` or `settings.json` has permission rules carrying one, or env entries such as `ANTHROPIC_API_KEY` with a literal value. It counts and names, never shows a value, and does not edit the file:

  ```text
  drsg: .claude settings hold secrets (values not shown): 2 permission rule(s) carry a plaintext secret; delete them; env ANTHROPIC_API_KEY hold(s) a plaintext value; move it to apiKeyHelper or a 0600 env file.
  ```

  For `ANTHROPIC_API_KEY`, set `"apiKeyHelper"` in that settings file to a script that prints the key from a 0600 file, then delete the `env` entry. Without `secret_redact.py` next to the hooks both checks are skipped and nothing else changes.

Within agent sessions, always use the `drsg-events` MCP tools (`event_post`, `event_list`, `event_done`). Command-line invocations of `event.py` (`post`, `list`, `done`) via Bash inside sessions are actively denied by the `pre_tool_use.py` hook, reminding the agent to use MCP tools instead. The CLI is reserved exclusively for humans in their terminal (if a user wishes to run the CLI directly inside an interactive Claude Code session, prepend `!`, e.g. `! python3 ~/.drsg-memory/tools/event.py list`, which runs the command in the user shell without triggering the hook). To inspect events from outside an agent session or see CLI usage:

```bash
python3 ~/.drsg-memory/tools/event.py --help
python3 ~/.drsg-memory/tools/event.py list
```

Both `event.py list` and `event_list` show every open Event, however many newer
ones were closed, and end with one line when some have stayed open more than 7
days — delivered but never closed, they would otherwise sink out of sight:

```text
2 open Events older than 7 days (act on or close): evt-kit-1786000000-83141f, evt-kit-1786000000-0e07d1
```

A refused post looks like this; rewrite the value as its variable name or `<hidden>`:

```text
drsg: refused: summary/ref looks like it carries a secret (github-token). Write the variable name or <hidden> instead of the value.
```

The path & token gate checks the same shapes, so a fake key committed to the kit fails `tests/test-all.sh`:

```bash
python3 tools/check-no-machine-paths.py tools tests skills claude
bash tests/secret-redaction.sh
bash tests/secret-command-guard.sh            # PreToolUse deny and SessionStart warning
```

Masking goes by shape: a secret that looks like none of these passes. Facts are not checked at all — the write-memory protocol and `claude/AGENT-EFFICIENCY.md` tell the model not to write values. Two boundaries to know: every project shares one daemon token, so any project's session can read every project's Facts, Events and Sessions; and turning on L3 (`DRSG_L3_CHAT`) sends the masked conversation tail to that provider. Projects installed before this change pick up `secret_redact.py` on the next `./setup.sh --project DIR`; until then `tools/install.sh --audit` reports their hooks as drifted.

## Refresh the runtime copies

Edit here, then rebuild the bundle and re-run its `setup.sh`. That is the same
path used to set a new machine up, deliberately — one way to do it rather than
two. `setup.sh` is idempotent, re-runs the installers' self-checks, and touches
no database. Re-running `setup.sh` is also required to register newly added global hooks
(such as `textual-tool-call-guard.py`) into `~/.claude/settings.json`. Add `--project DIR` when what you edited was under
`tools/templates/hooks/`: a bare run refreshes `~/.drsg-memory/tools/` only,
leaving each project's `.claude/hooks/` on the previous copy — the drift
`install.sh --check` reports afterwards. To refresh every registered project's
memory hooks in one pass, use `--all-projects`; it runs global setup once,
skips missing directories or projects without `.drsg/env`, and continues after
individual failures:

```bash
/tmp/drsg-harness-kit-*/setup.sh --all-projects --bin /path/to/drsg
```

```text
ok /path/to/project-a
skipped /path/to/archive (directory missing)
skipped /path/to/project-b (no .drsg/env)
FAILED /path/to/project-c (log: <per-project log path>)
summary: 1 ok, 1 failed, 2 skipped
```

Without `--addr` (or `DRSG_MEM_ADDR`), the project list comes from the daemon
that `DRSG_API` in `~/.drsg-memory/env` names — `serve.sh` rewrites that line on
every start. Only when the file has none does it fall back to `127.0.0.1:7700`.

The router and usage report are bundled but their project configuration is opt-in:
use `--router DIR`, `--usage-report DIR`, or explicit `--hub DIR` for both;
`--project` and `--repo` alone install neither.

## Textual tool call stop guard (`textual-tool-call-guard.py`)

When a model outputs a tool call purely as text markup (e.g. `<mcp__tool_name>{"arg": "value"}</mcp__tool_name>` or `<Bash>{"command": "..."}</Bash>`) without structured `tool_use` blocks, Claude Code mistakes it for a completed turn. `setup.sh` registers `textual-tool-call-guard.py` as a global `Stop` hook in `~/.claude/settings.json` (skip registration with `--no-textual-tool-call-guard`). When triggered, it blocks the turn from completing and instructs the model to reissue the call as a real tool call.

- Registered automatically on fresh setup or by re-running `./setup.sh`.
- Re-running `./setup.sh` is required to register it on machines deployed earlier.
- Multi-call outputs or text containing surrounding commentary are safely allowed without interruption.
- To skip registering it during setup:

```bash
/tmp/drsg-harness-kit-*/setup.sh --no-textual-tool-call-guard
```

To keep the hook registered but disable it at runtime:

```bash
DRSG_STOP_TEXTUAL_TOOL_CALL_GUARD_DISABLED=1 claude
```

To verify its registration:

```bash
python3 -c 'import json, os; d=json.load(open(os.path.expanduser("~/.claude/settings.json"))); print([h.get("command") for g in d.get("hooks",{}).get("Stop",[]) for h in g.get("hooks",[]) if "textual-tool-call-guard" in h.get("command","")])'
```

## Sensitive file read guard (`sensitive-file-read-guard.py`)

`setup.sh` registers this script as a global `PreToolUse` hook in `~/.claude/settings.json` with matcher `Bash|Read|Grep` (skip with `--no-sensitive-read-guard`). It denies, before they run, tool calls that would print the whole content of a file that may hold credentials, because that content lands in the transcript and is sent to the model. The deny reason names the file category and the safe alternatives, never the command. When one part of a compound command is denied, the reason also names that part by number and program, for example `Denied part: command 2 of 3 (jq, claude-config file)`, so the other parts can be sent again on their own; the program name comes from the guard's fixed list of readers and shells, so no command text is echoed.

- **Denied**: `.mcp.json`, `~/.claude.json`, `.claude/settings.json`, `settings.local.json`, `.env`, `.env.*`, `*.env`, the memory layer's `.drsg/env` and `~/.drsg-memory/env`, `.netrc`, `.npmrc`, `.pypirc`, `*.pem`, `*.key`, `id_rsa*`, `id_ed25519*` and their copies (`*.new`, `*.tmp`, `*.bak*`, `*.orig`, `*.old`, `*.save`) read by `cat`, `head`, `tail`, `less`, `sed`, `awk` and similar readers (also after `|`, `&&`, `;`, inside `$(...)`, `( )`, `{ }` and `for`/`while`/`if`/`case` bodies, after `timeout`/`nice`/`stdbuf`/`ionice`, and inside `bash -c '...'`/`sh -c`), by `grep`/`rg` without `-c/-l/-L/-q`, by `jq` with a filter that prints values, by `Read`, and by `Grep` with `output_mode: content`.
- **Allowed**: `jq` filters whose every output is a key name, a count, a type, a boolean (`has`, `==`, `test`, ...), a literal, a field named `type`/`url`/`command`/`matcher`, or a path that stays inside a settings file's `hooks` (`.hooks.PreToolUse[].matcher`, `.hooks.SessionStart`); `,`, `|`, `[...]`, `{...}`, `select`, `map`, `join`, `to_entries` (its `.key` is a key name) and similar combine them, and so does a `"\(...)"` string whose every part is allowed. `$name` bound by `--arg`/`--argjson` is a command-line value; `$name[0]` bound by `--slurpfile` is that file's root and is judged like `.`; in `EXPR as $v | ...`, `$v` is as safe as `EXPR`; `if ... then ... else ... end` is allowed when every branch is (a missing `else` prints its input); `map_values(f)` is judged like `map(f)`; `del(...)`, `with_entries(select(...))` and `PATH |= f` are no safer than their input; any other `$var` (also one filled by `--rawfile`), `env`, `input`, `debug` or any function not on the list is denied; a `jq` whose output is redirected to a sensitive file or its copy (an edit: `jq '<filter>' f > f.new && mv f.new f`; redirecting to any other file, such as `/tmp/x`, is denied); `grep -c/-l/-L/-q`, and a `grep` piped straight into `wc -l` (`grep -n KEY f | wc -l`); `ls`, `stat`, `wc`; sourcing an env file; writing to one; anything inside a heredoc body, which is data rather than commands; and `*.example*`, `*.sample`, `*.template`, `*.pub`.
- **Settings blocks** (user decision 2026-10-27): in `settings.json`, `settings.local.json` and `~/.claude.json`, values under the top-level `permissions`, `autoMode` and `statusLine` blocks may be printed, for example `jq -r '.permissions.allow[]?' ~/.claude/settings.json` or `jq -r '.statusLine.command' ~/.claude/settings.json`. Only the top level counts (`.projects[...].permissions` does not), `.mcp.json` is not included, and a token typed straight into `statusLine.command` would be printed. A slice that leaves out an end (`[7:]`, `[:3]`) and `// empty` are understood; read a config file in a command of its own, because a denied command does not run at all.
- It stops the casual `cat .mcp.json`, not a determined bypass; your own `!` commands do not go through hooks. A file name given through a variable assigned earlier in the same command (`f=.mcp.json; cat $f`, `for f in .mcp.json; do cat $f; done`), or as a glob or `{a,b}` that can match one (`cat .mcp*`, `cat .claude/*.json`; as in bash, a leading `*` does not match a leading dot), counts as that name; names known only at run time (`while read`, `$(ls)`, `xargs`, `find -exec`) are not seen.
- At session start, the project hooks also warn (terminal only) when `.mcp.json` holds a plaintext `Authorization` header, naming the server, never the value. `drsg-watch` is exempt: `codegraph-router.py` and `codegraph.sh` read its token verbatim and do not expand `${VAR}`, so it has to stay plaintext.

```bash
jq '.mcpServers | keys' .mcp.json
jq '.mcpServers[] | {type, url}' .mcp.json
jq -r '.hooks.PreToolUse[]? | .matcher + "  " + (.hooks[].command | split("/")[-1])' ~/.claude/settings.json
jq 'keys, (.env // {} | keys)' .claude/settings.local.json
jq -r --arg p "$PWD" '.projects[$p].mcpServers | to_entries[] | "\(.key) \(.value.type) \(.value.url)"' ~/.claude.json
jq -e '.env.CLAUDE_CODE_AUTO_COMPACT_WINDOW == "300000"' .claude/settings.local.json
jq -n -e --slurpfile a ~/.claude/settings.json.bak --slurpfile b ~/.claude/settings.json '$a[0].permissions == $b[0].permissions'
jq -c '.autoMode | if type == "object" then keys else type end' ~/.claude/settings.json
grep -c WDZT_AK config.env
grep -n WDZT_AK config.env | wc -l
grep -c '^DRSG_TOKEN=.' .drsg/env
for f in .mcp.json ~/.claude.json; do jq '.mcpServers | keys' "$f"; done
```

To skip registering it during setup:

```bash
/tmp/drsg-harness-kit-*/setup.sh --no-sensitive-read-guard
```

To keep the hook registered but disable it at runtime:

```bash
DRSG_SENSITIVE_READ_GUARD_DISABLED=1 claude
```

## Reviewed scripts only (`ego-script-guard.py`)

robotgo's `ego_script_start` runs a script with all the rights of the Windows account. In Claude Code, Codex and Antigravity it runs only a script that the reviewer project has approved, and then without asking; any other script is refused before it starts. In dsh any other script is refused too, and an approved one goes by the session's own permission mode. `setup.sh` always installs this. The reviewer project is the one named in `~/.drsg-memory/commit-auth.json` ([how to set it](tools/README.md#commit-authorization-tools-commit_auth_post--commit_auth_apply)); without it every script is refused.

**Executor.** Write the script to a file in the project, send it, and wait:

```text
event_post(recipient="/path/to/reviewer-project", kind="handoff",
           summary="Please review a script: exports the list, changes nothing", attach=["scripts/export.mjs"])
```

After the approval arrives, pass the whole file unchanged as `source` of `ego_script_start`.

**Reviewer.** Get the file with `event_fetch`, read all of it, and approve it in the reply. A script of your own goes out the same way with `event_post`:

```text
event_reply(event_key="evt-…", summary="Script approved", scripts=[".drsg/inbox/evt-…/scripts/export.mjs"])
event_post(recipient="box:/path/to/project", summary="Run this script as it is", scripts=["scripts/export.mjs"])
event_post(recipient="box:/path/to/project", kind="notice", summary="Do not run it again", scripts=["withdraw:<sha256>"])
```

- An approval is for this text in this project: one changed character, and it has to be reviewed again. Only the newline at the end of the file may be missing. Put values that change into the script before the review.
- It has no end and stays after the Event is closed, so the script can run again. `withdraw:` ends it; the sum is in the `ref` of the approval.
- When the check is not possible (the memory daemon does not answer, for example), nothing runs.
- In the reviewer project itself the guard says nothing: the agent's own permissions decide.
- **Codex:** the kit has one more hook for this and a wider one. Start `codex` once after the upgrade and trust them; until then it asks you about each script, unless you set that tool to be approved, and its other kit guards before a tool do not run.
- It is a guard for the tool, not a wall: a command that reaches robotgo's server some other way is not seen, and a process that can write the memory graph could forge an approval. If Antigravity cannot start the hook at all, your own `allow` rule for the tool decides.

## Forbidden literals guard (`forbidden-literals-guard.py`)

A pre-commit and commit-msg security check to prevent hardcoding sensitive identifiers (e.g. real client domains, emails, private endpoints) into repository commits and history.

- **List location**: Stored locally in `<project>/.drsg/forbidden-literals`.
- **Git protection**: The list file must be git-ignored and never tracked by git; otherwise the check refuses to run and exits 3.
- **Syntax**: Plain text substring match (case-insensitive); prefix lines with `re:` for regex patterns; `#` denotes comments.
- **No echo**: When a violation is blocked, only `file:line matches #index` is printed. The literal value itself is never echoed to terminal output or transcripts. Binary files are skipped.
- **Opt-out**: Disabled per repository via `git config --local drsg.forbiddenLiterals false`.

Check staged additions and commit messages manually:

```bash
cd /path/to/project
mkdir -p .drsg && echo 'example.test' >> .drsg/forbidden-literals
git check-ignore -q .drsg/forbidden-literals && echo ignored   # must print: ignored
python3 ~/.drsg-memory/tools/forbidden-literals-guard.py --staged
python3 ~/.drsg-memory/tools/forbidden-literals-guard.py --commit-msg /path/to/COMMIT_EDITMSG
```

Audit full repository history across all branches and backup references (`refs/original/`):

```bash
python3 ~/.drsg-memory/tools/forbidden-literals-guard.py --history
```

## Check it is healthy

```bash
~/.drsg-memory/tools/serve.sh status                  # memory daemon, db, token
~/.drsg-memory/tools/codegraph.sh doctor --dir <repo> # plane, sync, rules, guard
~/.drsg-memory/tools/install.sh --check               # deployed hooks vs templates
~/.drsg-memory/tools/install.sh --audit               # full 5-layer deployment audit across all projects
```

`install.sh --check` decides "which side is newer" from mtime, which `git
checkout` rewrites. Treat its direction as a hint and the md5 pair as the fact.

## Before you commit

The repository ships a pre-commit hook that runs `tools/check-docs.py`, so a new
command-line option or tool cannot be committed without its documentation.
Enable it once per clone:

```bash
git config core.hooksPath .githooks
```

To run every gate and contract test by hand:

```bash
bash tests/test-all.sh
```

