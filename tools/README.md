# Long-term memory layer for Claude Code

[中文版](README.zh-CN.md)

> Built for Claude Code; Codex can use it too (see “Codex entry points”). The hook contract (`SessionStart` /
> `UserPromptSubmit` / `SessionEnd` plus a transcript path) and the `claude mcp
> add` registration path are Claude Code's; porting to another harness means
> replacing `templates/hooks/` and those calls in `install.sh`, not the memory
> layer underneath. The two MCP servers (`codegraph-router.py`, `mcp_events.py`)
> are already harness-neutral — any stdio MCP client can register them today.

A one-command install that turns Dr Strange into persistent, cross-session
memory for [Claude Code](https://claude.com/claude-code) projects: the graph
remembers what earlier sessions concluded, and every new session starts with a
briefing instead of a blank slate.

The runtime has seven Python hook templates, an installer, and a daemon control
script. `drsg_hook_common.py` is deployed beside SessionStart, UserPromptSubmit,
SessionEnd and the detached L3 digest hook; `tools/drsg_rpc.py` is the shared
loopback-aware RPC client for six tools. `memory-backup.py` keeps its separate transport. No plugin,
no service to sign up for, no data leaving the machine.

The `tools/claude-model-picker.sh` Bash function asks which model to use before
an interactive `claude` starts. Unless `CLAUDE_PICK_MODELS` is set, it uses
`tools/claude-model-discovery.py` to query the configured gateway and falls back
to a static list on failure. Its runtime files are deployed with the tools, but
fresh installs leave it disabled. Enable during setup with
`setup.sh --model-picker`, or later run
`~/.drsg-memory/tools/claude-model-picker-config.sh enable`; disable with the
same command and `disable`. Ordinary setup/update runs preserve the current
choice. Full instructions are in the root README's “Model picker at startup”
section.

`lane-statusline-config.sh enable|disable` (or `setup.sh --lane-statusline`) shows
the declared Event lane in the status line; it is off by default. The label is
printed by `lane-label.py`. See the root
README's “Lane in the status line” section.

The same function can also show an Event-lane menu, served by
`tools/claude-lane-picker.py`, in projects that opt in with `.drsg/lanes`. It
runs only where the model picker is enabled; set `CLAUDE_PICK_MODEL=0` to keep
just the lane menu. See the same root README section.

The main-worktree/current-branch rule is installed by `setup.sh` by default,
independently of `--no-skills`. Manage its user-level import and persistent opt-out
with `~/.drsg-memory/tools/main-branch-workflow-config.sh enable|disable|status`;
`setup.sh --no-main-branch-workflow` also opts out. The marker is stored in
`$CLAUDE_CONFIG_DIR/.main-branch-workflow.disabled` (normally
`~/.claude/.main-branch-workflow.disabled`). This is guidance, not an enforcement
sandbox; it never switches branches.

## Codex entry points

Installed by `setup.sh --project DIR --codex`; usage is in the root README's “Codex” section.

`codex-hook.py` is the one hook command Codex runs, `codex-mcp.py` starts the Event
server, draws the footer with the Event lane (a server of its own, only with
`--lane-statusline`) and supplies the memory server's header, and `codex_project.py` reads the
list of projects that use Codex. Both entry points set `DRSG_HARNESS=codex`.

When a session starts or is resumed, `codex_graph.py` runs `codegraph.sh hook` for the project:
it starts the code-graph daemon if that is down and says so on the terminal, as in Claude Code.
After 8 seconds the session goes on and the start continues in the background. The checks of
`CLAUDE.md` and Claude Code's settings are left out.

A Codex process may own Events when it was started with `--no-daemon` and is not `exec`
or `review` (`codex_owner` in `event.py`, repeated in `drsg_hook_common.py`); any other
session sees them read-only. The lease files, lanes and owner checks are the ones Claude
Code sessions use. `event-poller.py` detaches from the Codex hook, wakes the session with
`codex queue`, names a session that began with that message through `codex app-server`, and
keeps running; `event-wake-relay.py` adds the text of the Events when
that message arrives, or blocks it.

`codex_transcript.py` turns a Codex session record into rows of a Claude Code transcript;
whatever counts or quotes tool use reads those: the session-end hook, L3, the reviewer
reminder and `agent-efficiency-retro`. When Codex changes its record format, this is
the file to update. `dsh_transcript.py` does the same for the events of a dsh session, for the
reminders before a turn ends, the session-end hook and `agent-efficiency-retro`. `codex_handoff.py` runs on `PostCompact`, builds the handoff from these rows
and stores it with `compact_handoff.py`.

`codex-shell.sh` defines the shell function `codex`; `codex_config.py` adds its line to
`~/.bashrc`. It runs `codex_launch.py`, which works out the arguments and the lane and then
becomes Codex (`exec`). When it fails, Codex runs as typed. It lists the Codex options that
take a value and the subcommands: update both lists when Codex gets new ones.

`codex-commit-guard.py` rewrites `git -C DIR commit` and `git -C DIR push` to
`cd DIR && git ...`, which Codex's approval rules can see, and denies the commit, push
and pull request spellings they cannot.

`codex_config.py` writes and removes the kit's entries under `CODEX_HOME` (default
`~/.codex`), and keeps everything else there unchanged. `codex_config.py statusline on|off`
switches the footer; `refresh` leaves that choice alone.

`codex-endpoint.py` connects Codex to an endpoint of the user's own. It edits `config.toml` with the
functions of `codex_config.py`, and builds the model list from `codex debug models --bundled`, so it has to be made
again after a Codex update. `PATTERN` names the model whose settings unknown models get.

```bash
python3 ~/.drsg-memory/tools/codex-endpoint.py set https://gateway.example/v1 --model NAME
python3 ~/.drsg-memory/tools/codex-endpoint.py set http://gateway.example:3458/v1 --plain-http
```

`codex_rules.py` makes the Codex wording of the shared rules in `claude/*.md`, which
`setup.sh` copies next to the tools. Edit only `claude/*.md`. When a sentence its table
replaces has changed, `tests/codex-config.sh`, `tests/codex-agents.sh` or `tests/dsh.sh` fails; update the table
with it. dsh and Antigravity get the Codex wording with the few changes in the tables `DSH` and `AGY`.

`dsh_config.py` does for dsh (deepseek-harness) what `codex_config.py` does for Codex, in one marked
block of `~/.dsh/cordis.patch.yml`. dsh has no hook commands, only plugins in its own process:
`dsh-plugin.mjs` passes each event to `dsh-hook.py`, which runs the same hook scripts and guards and
prints the text to add, a refusal or a question. `hook_run.py` is the part `codex-hook.py` and
`dsh-hook.py` share. The plugin only decides whether a question is asked, refused or dropped in the
session's permission mode, and logs its failures to `~/.drsg-memory/logs/dsh.log`:

```bash
python3 ~/.drsg-memory/tools/dsh_config.py check
```

Any session of `dsh web` may own Events; `dsh headless`, sub-agents and commands run inside dsh may not. One dsh
process holds many sessions, so `dsh-hook.py` names the process and the session to the scripts it runs, in
`DRSG_AGENT_SESSION=<pid>:<session id>` (`named_session` in `event.py`); leases, lanes and owner checks are the ones Claude
Code sessions use. Each session has lanes of its own: those in `DRSG_EVENT_LANES` when `dsh web` was started with it,
else those in `~/.drsg-memory/dsh-lanes/<session id>`, else the default lane. In a project with `.drsg/lanes` the plugin
asks the user of a new session, and again for `/lane`; `dsh-lanes.py` words the question from the list `claude-lane-picker.py`
makes and checks the answer. Until there is one, or when the menu fails, the session owns nothing. The label next to the title
is `dsh-lane-label/`, a plugin of its own because dsh finds a page's code through a `package.json`: `client.js` asks
`dsh-plugin.mjs` at `/drsg-kit/lane` every 3 seconds, and `dsh-lanes.py` words the answer. Of the sessions with the same directory
and lanes the plugin runs `event-poller.py` for the one opened first. When that exits with code 2, the plugin waits
until the session is idle and sends it a fixed message; `event-wake-relay.py` adds the text of the Events when the
message arrives, or the plugin drops it. An archived or closed session gives the lease back, and the next one takes over.

The plugin also gives each of these sessions the tools `event_list`, `event_post`, `event_reply`, `event_fetch`,
`event_done`, `event_take` and `commit_auth_apply`, under the names they have in Claude Code (`mcp__drsg-events__…`). It takes their
descriptions from `mcp_events.py` and runs that script for each call. It is not entered in dsh as an MCP server,
because dsh would start one for all sessions and not tell it which one calls. `event_done` and `commit_auth_apply`
work only in the session that owns the Event's lane; the stop button does not interrupt `commit_auth_apply`. After a
wake-up, and until the user writes something, a command that commits, pushes or opens a pull request is asked about
under automatic review as well: dsh's reviewer may take the words of an Event for the user's.
The seven tools themselves run in Auto review without the reviewer, as they do in Codex: it takes only the user's own words
for consent, so every reply to an Event would wait for a click. The checks of the tools stay: only the session that owns the lane
closes and commits, and `commit_auth_apply` compares reviewer, branch, parent, files and tree. In that mode a hook of the
experimental `hooks-claude-code` or `hooks-codex` package does not see these calls either.

`agy_config.py` does the same for Antigravity (`agy`), in two JSON files of `~/.gemini/config` that hold the user's entries as
well. `agy` runs one command per event, `agy-hook.py`, which runs the same hook scripts and answers in the shape `agy` wants.
It has no event for a prompt, a resumed session or a compaction, so `agy-hook.py` reads the new lines of the session record
before each call of the model, and keeps how far it read in `~/.drsg-memory/antigravity/<session id>.json`. `agy-mcp.py memory`
passes MCP messages from stdin to the memory daemon and adds the token, which `agy` could only take from its configuration.
`agy-mcp.py events` is the Event server; `agy` runs one for all sessions of a window and names the session in each call.

`agy_session.py` says which session a hook or a call belongs to and whether it may own Events (a window with `--no-server`), and
passes that on in `DRSG_AGENT_SESSION`, as for dsh. With the first message of the user, or at once with `AGY_WAIT=1`, the hook starts `event-poller.py`, which detaches as in Codex. To wake the
session it removes `.drsg/agy-wait.<session id>.<pid>` in the project: the model was told to run `drsg-events-wait`, the hook put
a loop that waits for that file in its place, and `agy` begins a turn when a background command ends. The poller stays outside
the sandbox `agy` may run commands in, where neither the daemon nor other processes can be seen. The text of the Events comes
from `event-wake-relay.py` before the next call of the model. Run as a program, `agy_session.py` prints the directory's name and the lane for the status line, with `context` the context used, and with `quota` what is left of the 5-hour and the weekly quota.

`agy-shell.sh`, sourced from `~/.bashrc`, defines the shell function `agy`; `agy_launch.py` decides what a start gets, with the
lane menu of `codex_launch.py`. It also puts the number in the project's `.drsg/agy-compact` into `AGY_CLI_AUTO_COMPACT_OVERRIDE`, the
only place `agy` takes a compaction limit from. It is a file of its own because setup writes `.drsg/env` anew each time.

`agy_transcript.py` translates agy's session record into the rows of a Claude Code transcript, as `codex_transcript.py` does for
Codex. `codex_handoff.py` makes the handoff of both. agy has no event for a compaction, so `agy-hook.py` runs it when it sees
the compaction in the record, before the next call of the model.

`agy_records.py` gives `session_end.py` the record of every session whose window is closed, because agy has no event for the end
of a session. The poller runs it when its window closes, and each session that begins runs it for the others.
It also saves the handoff of a session that was compacted and closed before the next call of the model.

To see whether the configuration is current:

```bash
python3 ~/.drsg-memory/tools/agy_config.py check
```

For tests only, `AGY_USERNS_FILE` names a file it reads in place of the system setting that says whether `agy` can build its sandbox.

To add another agent, add its line to `AGENT_TABLE` in `setup.sh` and a script that takes
`on`, `off` and `uses` with a directory, and `refresh`, like `codex_config.py`.

`codex_agents.py` writes a project's `AGENTS.md`: the blocks `CLAUDE.md` gets, made from
the same templates in `tools/templates/`. `codegraph.sh rules` and the opt-out options of
`install.sh` update it too. Where `CLAUDE.md` imports `AGENTS.md`, nothing is written: `codex-hook.py`
runs the same file at `SessionStart`, and it prints the blocks for the session.

It also links the kit's skills from `CLAUDE_SKILLS_DIR` (default `~/.claude/skills`).
This prints what is missing, including hooks not trusted yet:

```bash
python3 ~/.drsg-memory/tools/codex_config.py check
```

Codex also skips a hook that changed since you trusted it, and only Codex can tell. So `check`,
the audit and `setup.sh` ask it through `codex app-server`, which calls no model and takes
about a second. When it does not answer within 10 seconds, or cannot tell, `check` prints a
note and goes by the trust records alone.

## Code graph router and usage reporting

The runtime bundle includes the router and usage-report binaries, but project
configuration is opt-in. Use `codegraph-router-setup.sh` for router MCP access,
`codegraph-usage-setup.sh` for the Stop-hook report, or the explicit combined
`codegraph-hub-setup.sh` convenience wrapper. The usage report counts both
native local graph calls and routed `codegraph` calls; it is not installed by
`install.sh` or by default `setup.sh`.

## Offline task-cost report

`ticket-cost.py` is a separate, read-only CLI; it does not change the seven-section `retro.py` report. The example below runs from `tools/` so commands in this file stay relative to that directory. Explicitly select each project, transcript file and half-open UTC window. Repeating a transcript label selects multiple files for that project. `--json-out` is optional and refuses to overwrite an existing file.

```bash
cd tools
python3 ticket-cost.py \
  --project reviewer=/path/to/reviewer-project \
  --project executor=/path/to/executor-project \
  --transcript reviewer=/path/to/selected-reviewer.jsonl \
  --transcript executor=/path/to/selected-executor.jsonl \
  --since 2026-10-25T00:00:00Z --until 2026-11-01T00:00:00Z \
  --json-out ./ticket-cost.json
```

The JSON contains per-segment detail, three unattributed buckets, selected-window totals and UTC Monday-week/project/actual-model groups. Token values are transcript-reported usage, not a bill; missing/conflicting fields remain unknown rather than zero. Wall-clock seconds include waiting. Active seconds are a proxy from adjacent calls no more than 300 seconds apart, not CPU or staff time. Reviewer usage is shared across in-flight segments as a time-window estimate; overlap and outside-window usage stay in buckets. Task segments are heuristic Event-linked observations, not exact ticket reconstruction; unmatched or ambiguous terminal Events are counted in `totals.business.unmatched_terminal_count` and do not close a segment. `no_comparable_baseline` does not imply a model comparison.

The tool reads only the named files and never queries a daemon, model service, Event API or authentication config. Output omits transcript contents, Event keys, message/session IDs and local file paths. Exit `0` means complete or no samples, `1` means a partial report, and `2` means invalid input or a hard resource-limit failure; fatal errors do not write JSON. Defaults cap lines at 4 MiB, selected files at 200 / 1 GiB total, executors at 16, calls at 100,000, Events and segments at 20,000 each, concurrency at 128, models at 500, segment-model checks and output rows at 1,000,000 and 100,000 respectively.

Usage rows are deduplicated by `(project label, assistant message.id)`. Equal reported values across copies count once; distinct reported values for a field make only that field unknown, while missing/invalid copies do not erase a single legal value. Derived metrics use `total_input = input_tokens + cache_creation_input_tokens + cache_read_input_tokens` and `uncached_input = input_tokens + cache_creation_input_tokens`; all terms must be known. API integrity is reported separately and does not filter usage. Event `tool_use` / `tool_result` pairing is by `(project label, tool_use.id)` across all explicitly selected files, independent of file order; a terminal call is attributed once only when its Event is uniquely linked to one segment. A transcript label must also be declared by `--project`.

Business rollups include every complete segment, including segments with no attributed calls. Weekly and project time summaries count each segment once rather than once per model; model groups remain usage-only, so their wall-clock field is explicitly unknown/not model-attributed. Unknown timestamp attribution propagates through segment-model and model-group values and sample counts, while keeping business, integrity and known-value accounting independent. The terminal summary shows business, time and dimension/usage denominators and explicitly reports the no-baseline state.

Safe model labels retain normal routing characters (including `+` and `[1m]`). Other legal names use a deterministic `~model-<SHA256>` display label, consistently in details and groups, without merging their usage or revealing raw unsafe text. Weekly/project time metrics include `sample_count`, `mean` and `median`, computed independently from known segment values.

## Architecture

```
any Claude Code project                one shared daemon (~/.drsg-memory/)
┌────────────────────────────┐        ┌──────────────────────────────┐
│ .claude/hooks/ (4 scripts) │──RPC──▶│ a single `drsg serve`        │
│   session_start / end      │        │  holding memory.drsg         │
│   user_prompt / l3_digest  │        │  one Project node per repo   │
│ .drsg/env (points at it)   │        │  addr 127.0.0.1:7700         │
│ settings.local.json hooks  │        └──────────────────────────────┘
│ MCP: drsg @ /mcp           │──HTTP──▶ (several agents, one database)
└────────────────────────────┘
```

- **Shared, not per-project.** One daemon owns every project's memory. The
  native backend allows one process per database, so a daemon is the only way
  several agents — or several editors — can read and write one graph at once.
- **Separated, not mixed.** Each project is a `Project` node; Facts hang off it
  with `ABOUT` edges. Recall filters on the project's `path`.
- **Three ways in.** L1: structural facts the hooks mine from the transcript —
  files touched, commands run, tool outcomes. L2: conclusions the model writes
  itself, following a protocol injected at session start; this is where the
  value is, and it is *only* a prompt — nothing enforces or verifies it. L3:
  LLM distillation of the transcript tail (optional, off by default).
- **Two ways out.** SessionStart injects a compressed briefing for this
  project; UserPromptSubmit recalls Facts matching what you just typed, across
  *all* projects, labelled with where they came from.
- **The briefing is capped at 2000 characters.** It grows about 21 characters
  per Fact; past the cap the newest Facts are kept and a last line counts the
  rest, e.g. `（另有 37 条较早的 Fact 未列出）`. Set another limit, or `0` for none,
  in the project's `.drsg/env`; the next session start rebuilds the briefing:

  ```bash
  echo 'DRSG_BRIEFING_MAX_CHARS=3000' >> .drsg/env
  ```
- **Compaction keeps required context without repeating low-value sections.**
  SessionStart still runs on `compact` and stamps the existing Session node.
  After compaction it keeps the corrective `COMPACT_CONTEXT`, open Events, and
  write-memory protocol, while omitting `Briefing:` and `Recent sessions:`. On
  startup, resume, and clear, the current briefing and recent-session behavior
  remains unchanged.

## Prerequisites

- A `drsg` binary. `serve.sh` starts it; pass `--bin` or set `$DRSG_MEM_BIN`.
- **The `/mcp` endpoint on `drsg serve`**, for the MCP registration step. The
  hooks themselves only need `/rpc` and work without it.
- Python 3, `curl`, and `openssl` (token generation).

## Install

```bash
# from this directory
./install.sh /path/to/project --bin /path/to/drsg
```

**Restart the Claude Code session afterwards** — hooks and MCP servers are read
at startup.

L3 distillation is off unless you name a chat provider:

```bash
./install.sh /path/to/project --bin /path/to/drsg \
  --l3-chat openai            # or deepseek / qwen / ollama
```

`--l3-chat` also takes a raw OpenAI-compatible base URL — a self-hosted proxy,
say — but only against a daemon whose `digest.run` accepts one; with the preset
names above, any daemon will do. The provider contract is implemented by the
memory daemon, not by this repository.

### Default workflow permissions

`workflow_permissions.py` manages two scopes. Normal `setup.sh` runs (including
`--no-skills`) merge `Edit(//tmp/**)` and a marked `autoMode.allow` policy into
user `settings.json` under `CLAUDE_CONFIG_DIR` (default `~/.claude`). Project
installation merges exact allow entries into `.claude/settings.local.json`:
eight `mcp__drsg-events__` tools (`event_list`, `event_post`, `event_reply`,
`event_fetch`, `event_done`, `event_take`, `commit_auth_post`, `commit_auth_apply`) and 20
read-only code-graph tools, which auto mode then runs without asking its
classifier: fourteen `mcp__drsg-watch__` tools (`affected`, `attachments`,
`context`, `describe`, `describe_plane`, `fathom`, `get_node`, `history`,
`impact`, `list_planes`, `mounts`, `recall`, `trace`, `traverse`) and six
`mcp__codegraph__` tools (`graph_repos`, `graph_context`, `graph_impact`,
`graph_trace`, `graph_describe`, `graph_describe_plane`). Left out on purpose:
`cypher`, `query` and `graph_cypher` (they can write), `search` and `hybrid`
(they send the query text to an embedding service), `snippet`, `graph_snippet`,
`grep` and `graph_grep` (they return file text, credential files included, such
as `.drsg/env`, `.mcp.json` or a `.env` that `.gitignore` does not exclude, so
they stay with the classifier), `ask`, `algo`, `deployed`, and the write, mount,
attach, rebuild and digest tools. No wildcard is added for future tools. An
existing ask or deny rule
for any of these tools is kept and reported as `conflict:`. Batch setup uses the
same project installer.

From this directory, after authorizing persistent configuration changes:

```bash
bash ../setup.sh --project /path/to/project --bin /path/to/drsg --no-skills
# Or update just these permissions (no daemon or MCP registration changes):
python3 workflow_permissions.py apply --user
python3 workflow_permissions.py apply --project /path/to/project
# Read-only checks:
python3 workflow_permissions.py check --user
python3 workflow_permissions.py check --project /path/to/project
bash install.sh --audit
```

The temporary-workspace policy covers task-local scripts/results and non-sensitive
aggregates/locator metadata from sources already authorized for analysis. It does
not authorize new sensitive reads, raw sensitive copies, other tasks' file cleanup,
network operations, deployment, publishing or a script's other side effects.
The exact Edit rule is a path grant, not a content filter; the policy does not
turn it into one. Existing hooks and safety rules still apply. Tool permissions
never replace Event owner/lane checks or commit source/tree/branch/one-use checks.
No blanket shell/interpreter allow is installed, and static tests do not prove
how a live auto-mode classifier will judge a particular command.

Other settings and ask/deny entries are preserved. Required allow duplicates and
stale marked policy text are repaired; invalid configuration and symlink files
are refused. New files use mode 0600; existing file modes are preserved. Known
same-file ask/deny conflicts remain in place and cause exit 1 even after merging;
exit 2 means invalid/unwritable configuration. `check` never writes. Audit L2/L4
reports missing/duplicate rules, policy drift and known conflicts in these files,
not the final merged permissions across managed/user/project scopes. Review
conflicts manually; the installer never removes a restriction. Restart the
session after deployment. Applying these changes to real projects is a separate
deployment step, not part of running the isolated tests.

### Managed Compact instructions

The bundle's `setup.sh` manages a `# Compact instructions` block in each
project's `CLAUDE.md`. These standalone options change only that project's
instruction block and do not install or refresh the memory hooks:

```bash
bash ../setup.sh --no-compact-instructions /path/to/project  # opt out
bash ../setup.sh --compact-instructions /path/to/project     # restore/update
```

The direct installer has the same flags:

```bash
bash ./install.sh --no-compact-instructions /path/to/project
bash ./install.sh --compact-instructions /path/to/project
```

Opt-out state is stored outside the checkout under
`${XDG_CONFIG_HOME:-$HOME/.config}/drsg/compact-instructions-opt-outs/`, keyed
by the project's real path. While opted out, setup and audit do not read or
modify that project's `CLAUDE.md`. See the root README for the PostCompact
handoff storage and SessionStart behavior.

### Superpowers document archive

`superpowers_docs.py` merges project hook registrations and installs the
archive rule and exact allow entry. The direct installer accepts the same
per-project switches as `setup.sh`:

```bash
bash ./install.sh --no-superpowers-docs /path/to/project
bash ./install.sh --superpowers-docs /path/to/project
bash ./install.sh /path/to/project --bin /path/to/drsg --known-projects-file /path/to/projects.nul
```

`setup.sh --all-projects` passes its NUL-separated project list for basename
collision checks. If project discovery is unavailable during a single-project
install, the registry fallback is a warning and only the current project can be
checked. A known basename collision fails closed. Ownership state is stored
under `${XDG_CONFIG_HOME:-$HOME/.config}/drsg/superpowers-docs-state/`; a
missing or mismatched state is audit drift, and only a recorded allow is ever
removed. `install.sh --audit` checks the managed CLAUDE.md markers and rendered
rule, state, and the fixed guard registration (including when the feature is
opted out or the project is the reviewer itself). It does not audit
`permissions.additionalDirectories`; set that as you need.

The fixed `PreToolUse` registration matches `Bash|Write|Edit|NotebookEdit`.
The guard allows known readers (`cat`, `head`, `tail`, `sed` without in-place
mode, `grep`, `rg`, `ls`, `wc`, `sha256sum`, `cmp`, `diff`, `stat`, `cut`, `tr`,
`nl`, and `test`/`[` for checks such as `test ! -e <archive>/x.md`) and read-only
Git commands (`diff`, `log`, `show`, `status`) even when they mention the
reviewer. It checks visible static writes such as shell redirections, `tee`,
`cp`, `mv`, `touch`, `mkdir`, `rm`, `truncate`, `install`, `ln` and `sed -i`;
reviewer writes are allowed only inside this project's archive. All Git write
subcommands in the reviewer repository are denied: `add`, `am`, `apply`,
`branch`, `checkout`, `cherry-pick`, `clean`, `commit`, `fetch`, `init`,
`merge`, `mv`, `pull`, `push`, `rebase`, `reset`, `restore`, `rm`, `stash`,
`switch`, `tag` and `worktree`. Unrecognized or dynamic commands that visibly
involve the reviewer fail closed when the target cannot be proven safe. The
installed Claude Code CLI reports version `2.1.284`; MultiEdit is not exposed
in the available tool set, so it is not part of the matcher.

**Coverage limits:** this parser sees the Claude Code tool input, not every
side effect. `xargs` may forward or construct paths indirectly; an invoked
script can write into the reviewer repository from inside its own code without
a visible reviewer path in the command; and a path can change between the hook's
check and the operation (TOCTOU). The hook therefore is not a sandbox or a
substitute for review and OS/repository permissions. User `!` commands and
processes outside Claude Code do not pass through it. Do not rely on the guard
to constrain them.

The reviewer-path cache is `${XDG_CACHE_HOME:-$HOME/.cache}/drsg/superpowers-docs/reviewer-cache.json` (override with `XDG_CACHE_HOME`). It stores the config path, its `st_dev`/`st_ino`/`st_mtime_ns`/`st_size` signature, and the reviewer realpath—not credentials. The cache directory is created with mode `0700`, the cache file uses mode `0600`, and updates use atomic replacement. Each invocation stats the config and reuses a cache entry only while that signature matches; a changed or missing cache causes a reload. This cache is separate from the ownership state under `${XDG_CONFIG_HOME:-$HOME/.config}/drsg/superpowers-docs-state/`.

## Joining an existing daemon

If something already answers `/health` at the target address, `install.sh`
**joins** it rather than starting a second one. Every project then lands in the
same `memory` plane, separated by its `Project` node, and recall can reach
across them. Re-running the installer for an existing project reuses its
`.drsg/env` credential internally, without printing or passing it as a
command-line argument. It refreshes `drsg-events` and preserves an existing
`drsg` registration. If `drsg` is missing, it writes the entry straight into
`.claude.json` (token from the environment, not argv; mode kept, 0600 when the
file is new; a file that is not JSON is left alone with a WARN). A new project
joining needs no `--token`: the installer reads the token the daemon persisted
in `${DRSG_MEM_DIR:-~/.drsg-memory}/env` and uses it once the daemon accepts it.
Pass `--token` only when that file is missing or belongs to another daemon:

```bash
./install.sh /path/to/other-project --bin /path/to/drsg   # token from ~/.drsg-memory/env
./install.sh /path/to/other-project --bin /path/to/drsg \
  --addr 127.0.0.1:7700 --token <the daemon's token>      # only for another daemon
```

`install.sh --audit` reports a `drsg` entry whose Bearer token differs from the
project's `.drsg/env` (by sha256; neither value is printed).

To move a project that was installed against its *own* daemon, migrate its
memory first:

```bash
# 1. export from the old daemon
python3 migrate.py dump --api http://127.0.0.1:7701/rpc --token <old token> \
  --plane memory --out project-memory.json
# 2. import into the shared one (deduplicates by external key, never overwrites)
python3 migrate.py load --api http://127.0.0.1:7700/rpc --token <new token> \
  --plane memory --in project-memory.json
# 3. re-run the installer against the shared address (idempotent)
./install.sh /path/to/other-project --bin /path/to/drsg \
  --addr 127.0.0.1:7700 --token <new token>
# 4. once you've confirmed it, stop the old daemon
./serve.sh stop
```

Back up both databases first — stop the daemon, copy the directory, then start
the daemon again: `dump` and `load` talk to it over RPC.
`migrate.py` warns about and skips nodes with no external key; a `dump`
will tell you whether you have any.

### Loading a migration dump safely

Both `dump` and `load` accept `--limit` (default `100000`) for `graph.seed`.
If the source or target seed is truncated, the command exits `3`; `dump` does
not create or overwrite the output file, and `load` refuses before writing any
nodes. `load` is additive: it skips existing node keys and existing edges with
the same source key, destination key, type and canonical properties. Re-running
the same dump is safe. After a real load, `verify:` reports the imported node
and edge counts and `PASS` / `FAIL`; any write failure or missing item exits `1`.
`load --dry-run` reports planned create/skip counts without writing.

```bash
python3 migrate.py dump --api <source-rpc-url> --token <source-token> \
  --plane memory --limit 100000 --out project-memory.json
python3 migrate.py load --api <target-rpc-url> --token <target-token> \
  --plane memory --limit 100000 --in project-memory.json
python3 migrate.py load --api <target-rpc-url> --token <target-token> \
  --plane memory --limit 100000 --in project-memory.json --dry-run
```

Exit codes: `0` completed (or dry-run); `1` node/edge writes failed or
verification found missing data; `3` a seed was truncated. An empty dump keeps
the existing `nothing to migrate` exit code `1`.

`repair_dupe_key.py` has been removed: drsg 2.17 `digest.write` skips an
existing external key and `node.create` rejects duplicate keys, so this repair
is no longer needed. `setup.sh` does not prune old runtime files; after
upgrading, manually remove `repair_dupe_key.py` from the
`~/.drsg-memory/tools/` directory.

## Using the daemon of another machine (`remote.py`)

Run it on the machine without the daemon, behind an SSH tunnel
([set-up](../README.md#reviewer-and-executor-on-two-machines-optional)). `join`
reads the daemon's token from stdin, checks it, and writes token, address and
`DRSG_HOST` to `~/.drsg-memory/env` (0600); the token is never printed.

```bash
./remote.py join box                               # daemon at 127.0.0.1:7700
./remote.py join box --addr 127.0.0.1:7801         # another local end of the tunnel
./remote.py join box --again                       # this machine was reinstalled under its old name
./remote.py join box --addr hub.example:7700 --plain-http   # no tunnel, inside a VPN: unencrypted
./remote.py status                                 # daemon reachable? which projects are here?
./remote.py use local --reviewer /path/to/reviewer # a reviewer and a memory of this machine's own
./remote.py use hub                                # back to the other machine's; --yes leaves open Events behind
```

`install.sh` then takes address and token from that file, and neither it nor
`serve.sh` starts a daemon on this machine, unless `use local` switched it
([how it works](../README.md#a-reviewer-of-this-machines-own)). That writes `DRSG_LOCAL=1`
into the file, and what it needs for the way back into
`~/.drsg-memory/reviewer-switch.json`. Its own daemon takes over the tunnel's address and
token, so nothing in the projects changes.

The same script lets the other machine ask a code graph of this one
([how it works](../README.md#code-graph-of-the-other-machine)):

```bash
./remote.py share-graph /path/to/app --to hub          # on the repository's machine; `hub` is an SSH name
./remote.py drop-graph box:/path/to/app                # on the machine it was shared with
```

`share-graph` runs `remote.py add-graph` over SSH; do not run that one by hand. It
stores each graph in `~/.drsg-memory/remote-graphs/` (0600) and picks the tunnel's
port there, from 20000 to 29999. The registry of this machine's own graphs,
`~/.drsg-memory/graphs`, is not touched.

## Restarting tunnels that carry nothing (`tunnel-watch.py`)

Run it on the machine that opens the SSH tunnels
([what it does](../README.md#tunnels-that-repair-themselves)):

```bash
./tunnel-watch.py check                                # exit 1 when a tunnel does not work
./tunnel-watch.py install                              # writes ~/.config/systemd/user/drsg-keep-tunnels.service
./tunnel-watch.py uninstall                            # the tunnels keep running
```

`run` is what the service runs. Inside an agent's sandbox `check` may fail to reach
systemd or the ports; use an ordinary terminal.

## Repairing a Project key index

Use `repair_project_key.py` only when `WHERE key(p) = …` no longer finds a
Project but `WHERE p.path = …` still does. `DRSG_PROJECT_DIR` selects the
project whose `.drsg/env` supplies `DRSG_API` and `DRSG_TOKEN`; the utility uses
that daemon address. Run the dry run first and review the captured node and
every incident edge. Before applying, stop the daemon, copy the database
directory as a backup, then restart the daemon; the utility needs a live daemon
for the `--apply` RPC calls. It writes a JSON snapshot in the current
directory by default, or to the path passed with `--snapshot`.

```bash
DRSG_PROJECT_DIR=/path/to/project python3 ~/.drsg-memory/tools/repair_project_key.py \
  memory /path/to/project <project-key>
# Stop the daemon, copy its database directory, then restart it before applying.
DRSG_PROJECT_DIR=/path/to/project python3 ~/.drsg-memory/tools/repair_project_key.py \
  memory /path/to/project <project-key> --apply \
  --snapshot /tmp/repair-<project-key>.json
```

Exit codes: `0` dry run or repair verified; `1` post-repair verification failed;
`2` an edge or recreation failed (use the printed snapshot and failed-edge
records); `3` unsafe input, truncated graph data or snapshot failure before any
mutation.

## Options

| Option | Default | Meaning |
|---|---|---|
| `--bin <path>` | `$DRSG_MEM_BIN` or `drsg` | the binary to run |
| `--addr <host:port>` | `127.0.0.1:7700` | daemon listen address |
| `--token <t>` | reused or generated | explicit API token; existing projects reuse `.drsg/env`; a new project joining a running daemon uses `~/.drsg-memory/env`, so this is needed only when that file is missing or belongs to another daemon |
| `--l3-chat <name\|url>` | empty (L3 off) | preset name or OpenAI-compatible base URL |
| `--l3-key-env <v>` | the preset's own | **name** of the env var holding the LLM key (see below) |
| `--l3-model <m>` | the provider's own | model id, exactly as the endpoint lists it |
| `--l3-reasoning <e>` | unset | `reasoning_effort`; `none` stops a reasoning model truncating the JSON |
| `--restart-daemon` | off | stop an existing daemon first (new token or address) |
| `--check` | off | install nothing; report hook drift and exit 1 if any (below) |
| `--audit` | off | install nothing; run 5-layer full deployment audit |

## Running the daemon

```bash
./serve.sh start|stop|restart|status
# overrides: DRSG_MEM_DIR / DRSG_MEM_BIN / DRSG_MEM_ADDR / DRSG_MEM_TOKEN
# BIN and ADDR fall back to the values persisted in the env file, so a bare
# `restart` works with no arguments.
```

State lives in `~/.drsg-memory/`: `memory.drsg`, `env`, `serve.log`,
`serve.pid`.

**Changing the L3 key needs a daemon restart.** `start` exports the env file's
`KEY=VALUE` pairs into the daemon's own process environment; a daemon already
running under the old environment will keep sending an empty key and
`digest.run` will come back 401. Run `./serve.sh restart` after editing it.

## What an install actually does

1. Ensures the shared daemon is running, generating or reusing a token. With
   L3 enabled, the key's **value** is written to `~/.drsg-memory/env` *before*
   the daemon starts, so `start` can export it.
2. Copies all seven Python hook templates into `<project>/.claude/hooks/`, including `drsg_hook_common.py`, shared by SessionStart, UserPromptSubmit, SessionEnd, and L3 digest. `setup.sh` separately deploys the global `event-poller.py`.
3. Writes `<project>/.drsg/env` (`chmod 600`) — daemon address, token, and the
   L3 settings, with the key's **name** only.
4. Merges the SessionStart / UserPromptSubmit / SessionEnd entries into
   `<project>/.claude/settings.local.json`, keeping whatever is already there.
5. Registers two MCP servers (project scope): `drsg` against the daemon's
   `/mcp`, and `drsg-events` — a stdio server in this directory exposing
   `event_post` / `event_list` / `event_done` / `event_take`. The second one is separate on
   purpose: `Event` and `NOTIFY` are conventions this layer keeps on top of a
   soft-schema graph, and the engine that does not know what a Fact is has no
   business learning what an Event is.
6. **Self-checks**: daemon reachable, plane present, the project key resolving
   to a `Project` node, and a temporary Fact readable through the hooks' own
   recall query. Any failure exits non-zero and says so, rather than reporting
   a successful install of something that will silently do nothing.

Deployment commands are distinct: `setup.sh` deploys the global `event-poller.py`; `setup.sh --all-projects` copies the hook templates, including `session_start.py`, `session_end.py`, `l3_digest.py`, and their sibling `drsg_hook_common.py`, into registered projects.

Add `.drsg/` to the target project's `.gitignore`.

## Are the installs still in sync? (`--check`)

`templates/hooks/` is canonical and version-controlled; every
`<project>/.claude/hooks/` is a copy, and `.claude/` is gitignored in the
projects — so nothing about a deployed hook is tracked anywhere. With several
installs sharing one daemon, they drift silently.

```bash
./install.sh --check                    # every project the plane knows about
./install.sh /path/to/project --check   # just that one  (dir comes FIRST)
```

```
  ok    /path/to/project
  DRIFT /path/to/other-project
          user_prompt.py: 58c508dc != 311c8e74  (deployment is newer)
```

Exit 1 on any drift, so it works as a CI or pre-commit gate.

Drift runs **both** ways, and the fix differs, so the report says which side
is ahead by mtime rather than guessing:

- **template is newer** — an install got left behind. Re-run `install.sh` on
  that project.
- **deployment is newer** — someone edited a hook in place. Copy it back into
  `templates/hooks/` and commit, **or the next install silently reverts it**.
  This is not hypothetical: it is how this flag came to exist.

With no project-dir the list comes from the memory plane's `Project` nodes —
the same list recall itself walks. A project installed but never recorded is
invisible here for exactly the reason it is invisible to recall, which is more
useful than a second registry that can disagree with the first. The shared
`project_registry.py` reader is used by both `install.sh --check` and
`setup.sh --all-projects`; it uses `DRSG_PLANE` to select the memory plane
(default `memory`), and `--env` selects the daemon environment file instead of
the default. Scripts can request NUL-separated paths with:

```bash
python3 ~/.drsg-memory/tools/project_registry.py --nul
python3 ~/.drsg-memory/tools/project_registry.py --env <daemon-env-file> --nul
```

When a project's installed hooks differ from the runtime templates, SessionStart
shows a one-line human-visible refresh prompt with the shell-quoted install
command. It only reports drift; it does not run the installer. Run the shown
command yourself, adding `--bin <path>` if `drsg` is not on `PATH`.

## Full layered deployment audit (`--audit`)

`--check` only compares hook files against templates. Real deployment drift also occurs in runtime tools, global configuration, project settings, or code graph configurations. The `--audit` flag runs a comprehensive 5-layer audit:

- **L0: Project Discovery** (when running `--all`): Discovers known projects from the memory plane via proxy-safe connection, failing explicitly on discovery errors.
- **L1: Global Runtime Tools**: Compares `~/.drsg-memory/tools/` against the git `HEAD` release baseline and verifies execution permissions; uncommitted drafts are noted as advisory hints without failing audit.
- **L2: Global Configuration & Skills**: Verifies `~/.claude/AGENT-EFFICIENCY.md` and `~/.claude/CROSS-PROJECT-REVIEW.md`, skills, managed main-branch workflow state (enabled, intentional opt-out, or drift), global hooks, and `settings.json` permissions (`0600`).
- **L3: Project Memory Hooks**: Compares `.claude/hooks/*.py` in each project against canonical templates.
- **L4: Project Settings & Docs**: Checks `.claude/settings.local.json` registrations, `.drsg/env` credentials, `CLAUDE.md` cross-agent Event documentation, and that the `drsg` and `drsg-events` MCP servers are registered for the project in `~/.claude.json` (local or user scope; `$CLAUDE_CONFIG_DIR/.claude.json` when that is set, or the `--claude-dir` directory). A missing one is reported together with the command that registers it. It also reports the project's pre-commit hook (completeness-guard active, a custom hook, or none), looked up where git looks for hooks, so a `core.hooksPath` directory counts; this line is informational and never fails the layer.
- **L5: Code Graph Status**: Verifies code graph daemon health and `.mcp.json` port bindings, recognizing on-demand stopped daemons as normal state.

```bash
./install.sh --audit                    # audit all known projects across all layers
./install.sh /path/to/project --audit   # audit a single project
python3 audit_deployment.py --all --json  # machine-readable JSON output
```

To exclude unmanaged projects from failing `--audit`, place a `.drsg/audit-skip` file in the project's root.

## Is it working? (`analyze_recall.py`)

Both read hooks append one JSON line per decision to `<project>/.drsg/recall.jsonl`
— what was ranked, what was injected, what it cost, and how long it took.
Writing it can never fail a session; the record is made after the decision.

```bash
python3 analyze_recall.py            # every project the daemon knows
python3 analyze_recall.py --since 14
```

It pairs each injection with the reply that followed it in the transcript and
reports:

- **utilization** — of the facts injected, how many did the reply visibly use;
- **cross-project** — whether facts borrowed from another project are used at
  a rate comparable to local ones, which is the only honest way to decide
  whether sharing pays for its tokens;
- **dead facts** (injected repeatedly, never used) and **never-injected facts**
  (whose wording matches no real prompt);
- **cost** — injected characters, the briefing/protocol split, hook latency.

Utilization is a proxy and the script says so: it over-counts a reply that
merely acknowledges a memory, and under-counts a memory that worked by
preventing something — the toolchain fact succeeding looks exactly like a build
that simply did not fail. Read it as a floor and a trend. Below 30 recorded
sessions the script refuses to draw a conclusion at all.

The **control arm** is the one randomized readout. 15% of prompts are ranked
and logged but not injected, and `session_end.py` records each prompt's tool
calls and errors. The paired line takes every session that has both arms,
counts the sessions where treated prompts failed more often than suppressed
ones (and the reverse), and reads that count against the same count with the
arm labels shuffled inside each session (2,000 seeded shuffles):

```
  paired all errors  : treated worse in 57, better in 22, tied 6  → permutation p=0.091 (shuffled labels expect worse−better +20.1)
```

The shuffled expectation is not 0. The suppressed arm is small, so its error
rate is 0 more often by chance alone, and "treated worse" is the expected
majority even with no effect at all. Read `p`, not the raw count.

## Posting a to-do (`event.py post` / `event_post`)

For the execution-side review/acceptance stages and the one-time commit authorization boundary, see the [globally distributed workflow](../claude/CROSS-PROJECT-REVIEW.md) (installed as `~/.claude/CROSS-PROJECT-REVIEW.md`, read on demand); this README covers Event mechanics only.

`event.py post` and the `event_post` MCP tool share one implementation. Project paths passed to `event_post`, `event_list` and the CLI may use symlink aliases; they are resolved to their real paths. The MCP tool refuses the session's own project as recipient: an Event is for another agent, so write a Fact to remember something here, or tell the user directly. Give a
to-do code-graph symbols and a verb, and the recipient gets an imperative
`↳ graph first:` line under it. When a handoff's summary reads like a change to
a judgment (a guard, a filter, a skip, a pause) and the verb is not `impact`,
the reply ends with one line of advice. The Event is posted either way.

A reply may identify the Event it answers with MCP field `reply_to` or CLI
option `--reply-to <event-key>`:

```bash
python3 ~/.drsg-memory/tools/event.py post /path/to/reviewer-project \
    "验收通过：已完成检查" --kind notice --reply-to evt-my-project-1791620000-a1b2c3
```

The target must be an Event sent by this recipient to the current project; its
NOTIFY edge must also target the current project. Old Events without a stored
sender path cannot be verified and are rejected with this prompt to resend
without `reply_to`, adding the context in the body:

```text
reply_to 指向的 Event 是旧格式（没有 from_path），无法核对来源；请去掉 reply_to 重发，正文里写明在回复哪一条。
```

Missing or misdirected Events are rejected with a prompt to check the key or
resend without `reply_to`.  The reply association only adds context in wake-up
text and `event_list`; it does not authorize actions or close the original Event. The original Event owner still closes it with
`event_done`. Both projects must deploy the updated `drsg-events` runtime and
restart Claude Code before using `reply_to`; if you deploy manually, run the
setup command from your own shell with the `!` prefix.

A follow-up can replace an earlier to-do the sender itself posted: pass MCP
field `supersedes` or CLI option `--supersedes <event-key>`. The new Event is
posted first; only then is the old one set to `done` with
`superseded_by=<new key>`, and the reply ends with `superseded <old key>: done`.
Typical use is a "continue now" message after the recipient got stuck, which
otherwise leaves two open to-dos for the same work:

```text
event_post recipient=/path/to/other-repo summary="现在继续：…" kind=handoff
           reply_to=<their blocked notice> supersedes=<your first dispatch>
```

```bash
python3 ~/.drsg-memory/tools/event.py post /path/to/other-repo \
    "现在继续：按新计划做" --supersedes evt-other-repo-1791620000-a1b2c3
```

Only an Event that is still `open`, was sent by this project (its stored
`from_path` is this project) and is addressed to the same recipient can be
superseded; anything else, including old Events without `from_path`, is
refused before anything is written. The recipient's owner lease is not
consulted, because the sender is withdrawing its own to-do rather than handling
it. If closing the old Event fails, the new one stays posted and the error
names both keys, so the recipient can close the old one by hand. `event_list`
shows `↳ 取代 <old key>` under the new Event.

These invariants prevent silent failures: Event recipients are matched through
`Project.path` rather than a potentially shadowed key; the Event node and its
`NOTIFY` edge are written together; and close operations use `key(e)` because
`e.key` can match nothing without an error. Timestamps are integer Unix seconds;
an ISO string can compare false silently. Events are separate from Facts because
recall is ranked and lossy, while a to-do must arrive intact. Use the MCP tools
rather than hand-written Cypher so the Event and its `NOTIFY` edge are created
together. Put code-graph `symbols` and `verb` in their fields: `summary` is
truncated to 80 characters, so a key there can lose the tail that identifies it.
Receiving needs no tool call, and agent sessions must not run `event.py` through
Bash; the hook and poller deliver the Event through their supported paths.

```bash
python3 ~/.drsg-memory/tools/event.py post /path/to/other-repo \
    "粘性取号缺代理判断" --symbol getSchedulableAccount --verb context
```

```
posted evt-other-repo-1791400000-1a2b3c to /path/to/other-repo
↳ graph first: context `…getSchedulableAccount` (plane other-repo)
  (resolved against plane other-repo)
advice: this reads like a change to a judgment ('判断') — verb=impact lists every caller by distance; context walks one hop
```

Re-post with `--verb impact` when the change has to reach every path that makes
the same decision.

### Projects on another machine

Machines can share one daemon. On a machine that uses the daemon of another one,
`DRSG_HOST=<name>` in `.drsg/env` names this machine, and its projects are stored
as `<name>:<directory>`. Projects on the daemon's own machine keep their bare path.
A recipient is written the way it is stored:

```bash
python3 ~/.drsg-memory/tools/event.py post box:/path/to/project "please look at X" --kind notice
```

- On the joined machine a bare path means its own project or one next to the
  daemon. When both exist the post is refused; write `box:<directory>` or
  `hub:<directory>` (`hub` is always the daemon's machine).
- `event_reply` needs no address: it goes back to the machine the Event came from.
- `setup.sh --all-projects` and the audit take only the projects of the machine
  they run on.

### Files that go with an Event

On another machine the path in `ref` leads nowhere, so files can travel along
(`event_files.py`, as `EventFile` nodes next to the Event):

- `event_post` and `event_reply` take `attach` (text files or directories of this
  project, at most 20 files of 1 MiB). For a recipient on another machine, files of this project that
  `ref` names are attached without asking.
- `candidate: {"files": [...], "force_paths": [...]}` sends the uncommitted state of
  those files for review: the tree on top of HEAD and a Git pack with what no remote
  has (at most 16 MiB). Nothing is staged.
- From a repository without a remote, or with `git config drsg.candidate diff`, only the
  diff goes, with ten lines around each change: no pack, no commits below it. Values that
  look like a secret and were there before are masked in it. A file with a secret of
  several lines, such as a private key, is refused: leave it out and commit it yourself.
- Files that may hold credentials, and text that looks like one, are refused in both; for
  a candidate also in the commits below it that no remote has. Like the
  other checks for secrets it goes by names and shapes, so it can miss one.
- The recipient calls `event_fetch(event_key)`. Documents land in
  `.drsg/inbox/<event-key>/`. For a candidate it passes `repo`, a clone on its own
  machine: only Git objects are added there, and the answer names the `git diff` and
  `git archive` commands for that tree.
- Closing the Event deletes its files from the daemon, so fetch first.
- `scripts` is for the reviewer project only: the files are attached, and their sums are stored on the Event, where
  `ego-script-guard.py` looks for them (below). `withdraw:<sha256>` in place of a file takes an approval back.

## MCP Event listing (`event_list`)

`event_list` accepts an optional integer `limit` from 1 to 200. For `status="all"`, the default is 20 newest Events. It first runs a bounded count query with the same recipient filter, then fetches at most `limit` rows. When the count is available and more rows exist, it appends `另有 N 条未列出，传 limit 看更多`. If the count query fails or returns a non-integer, it fetches `limit+1` rows and, when truncated, appends `还有更多未列出，传 limit 看更多` without a number. The count uses the daemon's supported `count(*)` projection.

`limit` applies only to MCP `status="all"`. `open` and `done` keep their existing status-filtered `STATUS_CAP` and filter-before-LIMIT behavior, regardless of `limit`. The `event.py list` CLI remains unchanged.

### Commit authorization tools (`commit_auth_post` / `commit_auth_apply`)

The candidate `commit_auth_post` MCP tool takes `recipient`, 40-character
`tree` and `parent`, explicit `target_branch`, exact `files`, `force_paths`
(always present; `[]` when empty), and verbatim `message`. The target branch may
be any valid name, but its ref must point at the authorized parent. It recomputes
the tree from the parent with a temporary index; those temporary-index Git
commands disable hooks with `-c core.hooksPath=/dev/null` to avoid executing
recipient hooks during review. `git add` still writes blob objects to the
recipient repository, so auto mode may classify this as a cross-project write. Only paths
listed in `force_paths` use `git add -f`; it must be a subset of `files`.

Authorization fields are stored as structured Event properties. The tool and
the Event do not authenticate the user: the sole authority remains the
user-global `CLAUDE.md` exception. The `commit_auth_apply` tool accepts only
`{"event_key":"<key>"}`; it reads the Event itself, verifies the open
handoff, matching tree prefix, and `NOTIFY` recipient path, then checks the
parent and authorization tree. A temporary-index preflight must match before it
touches the executor's formal index; the formal index must initially match the
parent. Before formal staging, it inspects only Git's effective hooks directory
(`core.hooksPath`, otherwise `git rev-parse --git-path hooks`), follows symlinks,
and hashes the active commit hooks. Only the pinned kit pre-commit hooks are
accepted; all other executable commit hooks are refused with their names and
resolved paths. Normal `git commit` runs accepted hooks; `--no-verify` and
plumbing commands are never used. A hook failure stops without retry and
surfaces its output (recognizable secret values are redacted). After commit, the
tool verifies `HEAD^`, `HEAD^{tree}`, and the exact commit message. If a hook or
race made them differ, the commit remains local and the tool reports the
mismatch; it never automatically resets or amends. When the commit does not
happen (a hook refused it, say), the tool puts the formal index back to the
authorized parent tree, so the files are no longer staged and the next
`commit_auth_apply` starts clean; the error ends with
`formal index restored to authorized parent tree`. If HEAD moved, it touches
nothing and says so; if restoring fails, the error tells you to run
`git reset --mixed HEAD`. On success its last line,
`receipt: post kind="notice" to <reviewer> with reply_to=<event-key>`, names
where the commit receipt goes, so the executor never reads `commit-auth.json`. It never pushes, creates a
PR/tag/release, or closes the Event; after successful verification, the
executor's Event owner closes it with `event_done`.

If auto mode blocks either authorization action, stop. Do not switch to Bash or
another MCP tool to retry the same tree; the reverse switch is also prohibited.
In Codex `commit_auth_apply` is offered only to a session started with
`codex --no-daemon`, and `commit_auth_post` never.

Both tools are off until you name the reviewer project yourself in
`~/.drsg-memory/commit-auth.json`; setup never writes that file. With it,
`commit_auth_post` runs only in that project, and `commit_auth_apply` accepts
only Events whose `from_path` is that project. This stops a mistaken
authorization coming from any other session; it is not authentication against a
hostile local process.

Turn the tools on (replace the path with your reviewer project):

```bash
! printf '{"reviewer": "%s"}\n' /path/to/reviewer-project > ~/.drsg-memory/commit-auth.json
```

With reviewer and executor on two machines, both have this file with the same line:
the reviewer project as the memory stores it, `/path/to/reviewer-project` when it is
next to the daemon and `box:/path/to/reviewer-project` when it is on `box`.
`commit_auth_post` then also needs `repo`, the clone `event_fetch` put the candidate
into: tree, parent and file list are checked there, and branch and HEAD by
`commit_auth_apply` on the executor's machine. For a candidate that came as a diff leave
`repo` out: the authorization has to name what came with that diff, and
`commit_auth_apply` computes the tree.

To let an authorized commit go through without a permission prompt, allow only
the apply tool in `~/.claude/settings.json`. Bash `git commit` keeps its `ask`
rule and still prompts:

```bash
! python3 -c 'import json,pathlib; p=pathlib.Path.home()/".claude/settings.json"; d=json.loads(p.read_text()); a=d.setdefault("permissions",{}).setdefault("allow",[]); assert isinstance(a,list), "permissions.allow is not a list; edit manually"; t="mcp__drsg-events__commit_auth_apply"; a.append(t) if t not in a else None; p.write_text(json.dumps(d,ensure_ascii=False,indent=2)+"\n")'
```

Paste it as one line. If your terminal breaks it across lines, Python stops with
`IndentationError`; save the `python3 -c` argument to a file and run that file
instead.

Turn them off by deleting `~/.drsg-memory/commit-auth.json` and removing
`mcp__drsg-events__commit_auth_apply` from `permissions.allow`.

## Synchronous Event body relay (`event-wake-relay.py`)

The poller persists pending Event keys before consuming local seen eligibility. The synchronous global PostToolUse and UserPromptSubmit hooks return additionalContext; Stop returns block/reason, including when stop_hook_active=true. Empty async wakes can therefore recover without another user prompt. The original asyncRewake signal, kick, lease priorities, renudge schedule and other Stop guards remain unchanged.

A pending file is at most 64 KiB and contains identities/keys, not cached Event bodies or credentials. Delivery re-fetches the currently open keys and rechecks project/session/PID/start/lease/lane/claim before output. Text is bounded to 8192 characters; oversized entries stay pending and the message points to the drsg-events event_list tool for this project. There is no RPC when nothing is pending. A hook has a 2-second internal deadline under its 3-second registration timeout.

A successful synchronous write/flush consumes that generation only; it is not a model receipt or Event completion. Normal async delivery may be followed by one synchronous supplement: continue existing work, do not restart it. Crashes after output may repeat a supplement. Before a Stop block, a separate durable budget is reserved; failed output/accounting cannot cause endless Stop blocks for that generation. Later successful tools/prompts can retry pending work. RPC/state failures fail open, without replaying unverified cached text. API/model failure or no future hook is not guaranteed to recover automatically. SessionEnd cleans only the matching instance; old dead-instance state expires after 14 days.

Once the text is out, the relay also writes the Event's receipt (`seen_at`, `seen_by`) unless it has one, so the sender's `event_list` changes from `unseen` to `seen 2m ago` when an idle session is woken, in every agent. It is best effort: one request of at most 0.5 seconds, and a failure costs only the receipt. `unseen` therefore means that there is no receipt, not that nobody has the Event.

From the kit repository root, validate without deployment:

```bash
bash tests/event-wake-relay.sh
bash tests/event-wake-relay-mutations.sh
RUN_EVENT_WAKE_RELAY_NATIVE=1 bash tests/event-wake-relay.sh
python3 -I tests/event-wake-relay-mutations.py --control survivor
python3 -I tests/event-wake-relay-mutations.py --control broken
```

The last two commands must exit 1 and 2 respectively; they are not successful self-checks. Without the opt-in, native probes explicitly SKIP. Native probes require the A1 pinned CLI hash below; they invoke no real model and modify neither the CLI nor real settings. `--production` on the native probe selects this actual relay, rather than the A1 synthetic formatter. `RELAY_MUTATION_TRACE` is an internal test-only readiness marker, not a runtime setting.

Installation/update is separate and writes persistent user configuration. Only after explicit user approval, run from the kit root:

```bash
bash setup.sh --no-skills
```

Restart Claude Code sessions afterwards. A fresh `--no-event-poller` setup skips relay registration too; that flag does not remove existing hooks. For rollback, use `/hooks` to remove only the three synchronous registrations whose command names event-wake-relay.py, retaining event-poller.py and every unrelated guard; restart sessions. Old pending files are inert without these registrations. Do not replace the whole settings file or roll back seen/done/schema data. A normal setup enables these registrations again; L2 audit reports their absence or misconfiguration. No rollback is performed automatically.

## To-do poller (`event-poller.py`)

`setup.sh` registers it as four **global** hooks in `~/.claude/settings.json`
(skip with `--no-event-poller`). Every session then checks its project's open
Events every 15 minutes **without a model call**, and wakes the model only when
there is one this session has not been told about yet.

- **How it stays model-free.** `SessionStart`, `Stop` and `StopFailure` (a turn
  that ended in an API error) run it as an
  `asyncRewake` hook: Claude Code keeps it in the background and wakes the model
  only on exit code 2. Idle rounds sleep, ask the daemon over RPC, and print
  nothing. The fixed wake guidance is one exact, complete line; the former
  80-character budget no longer applies:
  `按 Event 流程处理：handoff 直接处理；收到审核方发来的、无需后续执行的普通通过判定 notice（如 summary 以「验收通过：」开头），只关闭该判定 Event，不回“已收到”回执；收到交付方回执或评审请求时，按 ref 审阅，对原发送方发出判定后关闭该交付 Event；要求返工/继续执行或带提交授权的 handoff 不适用普通通过 notice 的只关闭规则，仍按相应流程处理；commit/push/PR 等仍先等用户确认。`
  In particular, an ordinary pass-verdict notice that requires no further work is
  closed with `event_done` and gets no acknowledgement; as reviewer, handle a
  delivery sender's receipt or review request (whether a `notice` or `handoff`)
  by reviewing its `ref`, sending the verdict to that Event's original sender,
  then closing the delivery Event.
  Rework, follow-up conditions, and commit-authorization handoffs still require
  their prescribed work and checks. These examples do not grant commit, deploy,
  outbound-message, or other tool permissions. Event fields, owner/lease notices,
  graph hints, and re-nudge content are rendered separately. Relay text remains
  capped at 8192 characters; oversized Events stay pending and point to
  `event_list`.
- **One poller per project, held by a lease.** Two sessions in the same
  directory would both act on the same Event. The right to poll is a lease
  naming a session and its Claude Code process (pid + start time), not a lock
  held by the poller: the poller has to exit to wake its model, and a lock that
  died with it would hand the project over exactly when the first session starts
  working. A waiting session takes the lease over within a minute of the holder's
  process disappearing — clean exit (`SessionEnd` releases it) or not. A holder
  that is stopped (`Ctrl+Z`, state `T`) or a zombie counts as gone too: it can no
  longer act on a wake-up. A holder whose process lives but whose poller died
  (killed, crashed: its `<session>.<pid>.pid` still names a process that is
  gone) is taken over once the lease has gone unrefreshed for
  `EVENT_POLL_LEASE_STALE` seconds (default five `EVENT_POLL_TICK`s, 300). A
  poller that exited to wake its model removed that file first, so a session
  busy with a woken turn keeps the lease however long the turn runs. A holder
  that is merely idle with a live poller is never taken over automatically; use
  `event_take` or `--take` for that.
- **A background session yields to a foreground one.** In a background session
  (`claude --bg`, under `claude bg-pty-host`) `/exit` only detaches; the process
  lives on and so would its lease. Whether a client is attached is not exposed,
  so a foreground session in the same project takes the lease from any
  background holder within a minute — even one you are attached to. Background
  sessions never take it from each other. `claude stop <id>` still releases it
  at once.
- **Re-armed by `Stop`.** After a wake-up the poller is gone; the next `Stop`
  starts it again. A `Stop` while it is running exits at once.
- **One re-nudge for a still-open handoff.** After its first wake, a handoff that
  remains open is announced once more after `EVENT_POLL_RENUDGE` seconds (default
  `1800`). Set `EVENT_POLL_RENUDGE=600` in the poller's environment for ten
  minutes. The separate wake says how long it has waited and asks to continue
  existing work or send the sender a notice explaining what is awaited. This is
  one retry for the same Event, not a new Event or a lease change; notices are
  never re-nudged.
- **Kicked by the sender.** After writing an Event, `event.py post()` (which the
  `drsg-events` MCP tool also goes through) touches `kick` in the recipient's
  state directory, if that directory exists. A waiting poller stats that file
  every second (`EVENT_POLL_KICK_STEP`) and asks the daemon at once when it
  changes, so an idle session sees a new Event within a second or two instead of
  at the next 15-minute check. Same machine only; a missed kick just leaves the
  15-minute interval in charge.
- **Silent on failure.** No `.drsg/env`, daemon down, bad answer: logged and
  retried next round, never a wake-up.
- **One-shot sessions do not poll.** A session whose own Claude Code process has
  `-p` or `--print` as a separate argument takes no lease and starts no polling;
  `poller.log` records `diag branch=skip_non_interactive`. Only that is
  recognised. A run without `-p` whose input and output are not a terminal, and an
  Agent SDK session, are not covered and may hang in a project with this kit; as a
  workaround pass `--settings '{"disableAllHooks": true}'`. To verify, in such a
  project run `timeout 60 claude -p --model haiku "Reply with the word ok."`.
- State and log: `~/.drsg-memory/poller/<project-hash>/` (`lease.json`,
  `lease.<lane>.json` and `claims.json` when lanes are used,
  `<session>.<pid>.seen.json`, `<session>.<pid>.pid`, `poller.log`; `<pid>` is
  the Claude Code process). With a project on another
  machine in the graph the daemon is asked every 60 seconds instead of every 15
  minutes (`EVENT_POLL_REMOTE_INTERVAL`, seconds): a sender there cannot touch
  `kick`. Tuning for tests: `EVENT_POLL_INTERVAL`,
  `EVENT_POLL_TICK` (seconds); `EVENT_POLL_FAKE` names a JSON file of Events that is read
  instead of asking the daemon; `EVENT_POLL_OWNER_PID` stands in for the Claude
  Code process, in the poller and in the hooks' owner line; a value that is not a
  number is ignored. In a background session running as `…/claude/versions/<n>`,
  that process is deliberately the session's `claude bg-pty-host` parent (one per
  session, observed 2026-12-05); only the one-shot check looks at the session
  process itself.
- After a takeover, Events the previous session was woken for but did not close
  are announced again — also to a session that takes the lease back: the poller
  cannot tell "half done" from "done, waiting for the user", so the wake-up text
  asks to check the working tree first.
- **One owner, every session sees.** The lease holder is the project's Event
  owner: it alone is woken to act. Two terminals running `claude --resume` on the
  same session id are two processes, and only one of them holds the lease; when it exits, the
  other one's poller is left running, takes over within a minute and is told
  about every open Event again. Every session still lists the open Events (at
  startup and before a prompt), with one line on top saying which it is:

  ```text
  本会话是这个项目的 Event owner：按 Event 流程处理。
  Event owner 是会话 f8e05069（pid 3651），本会话只读：……不要执行这些 Event；本会话调 event_done 会被拒绝，用户明确要求本会话接手时才带 force。……
  现在没有 Event owner（只是当前快照）。轮询器通常会在几秒内取得租约并稍后唤醒本会话；收到那次唤醒后，以它为准。在那之前本会话只读，不要执行这些 Event。
  ```

  When the owner's transcript (`~/.claude/projects/<project>/<session>.jsonl`)
  has not changed for an hour or more, the line says so — `Event owner 是会话
  f8e05069（pid 3651，已空闲 5 小时）…`, and for a lane `any-auto-register（会话
  f8e05069，已空闲 5 小时）`. A terminal lost with a closed VS Code window keeps its
  process, and so the lease, alive: find it with `Terminal: Attach to Session`
  and `/exit` there, or end that pid, and this session's poller takes over.

- **Lanes: one owner per sender.** A project that many projects send to (a
  reviewer) can run one session per sender. Start a session with
  `DRSG_EVENT_LANES` set to sender names — the sender's directory name, as
  `from_project` shows it in `event_list` — and it is woken only for Events from
  those senders, and closes only those. A session without the variable is the
  default lane and gets every other sender:

  ```bash
  DRSG_EVENT_LANES=any-auto-register claude
  DRSG_EVENT_LANES=drsg-harness-kit,sub2api claude
  claude
  ```

  **Background sessions declare their lane differently.** Pass it in
  `--settings` as `DRSG_BG_LANES` (comma-separated like `DRSG_EVENT_LANES`):

  ```bash
  claude --bg "<task>" --settings '{"env":{"DRSG_BG_LANES":"sub2api"}}'
  ```

  `DRSG_EVENT_LANES=sub2api claude --bg` does not work: a background session
  runs under the background service, and a running service does not take the
  caller's environment. A background session therefore ignores
  `DRSG_EVENT_LANES` and holds the default lane unless it declares one; its
  SessionStart line says which, for example `当前声明车道 sub2api（后台会话：本会话声明）`
  or `默认车道（后台会话：默认，未声明 DRSG_BG_LANES）`. Limits:

  - If the service's own environment carries `DRSG_BG_LANES`, a session
    declaring that same value cannot be told apart from one inheriting it: it
    holds the default lane and its line says so. Stop the service and start it
    from a shell without the variable (running background sessions are affected
    by stopping it):

    ```bash
    claude daemon stop --any
    env -u DRSG_BG_LANES claude --bg "<task>" --settings '{"env":{"DRSG_BG_LANES":"sub2api"}}'
    ```

  - The status line shows a background session's lane as `lane(bg):…`, or
    `lane(bg?):default` when it cannot tell. A status line written by an earlier
    kit version is upgraded by `setup.sh`, or by
    `~/.drsg-memory/tools/lane-statusline-config.sh enable`.
  - After `claude stop`, resuming the session in the foreground (`--resume`)
    takes the lane of that shell.
  - `claude-model-picker.sh` has no lane menu for `--bg` / `--background`.
  - Sessions already running when the kit is upgraded can keep a lane lease
    they inherited from the service until they are restarted
    (`claude respawn --all`).

  Each lane has its own lease (`lease.<lane>.json`, same rules as `lease.json`).
  A sender whose lane has no live owner falls back to the default lane, so when
  a lane session exits its Events are taken over and announced again. An Event
  stays with the lane first woken for it (`claims.json`) while that lane has a
  live owner: a lane session started later does not get an Event the default
  session is already working on, only the sender's new ones. Nobody declaring a
  lane means only `lease.json` exists and nothing changes. With lanes, the
  owner line reads, for example:

  ```text
  本会话是车道 any-auto-register 的 Event owner：只执行待办轮询唤醒你处理的 Event；列表里其他 Event 只读，不要执行，也不要 event_done。
  本会话是这个项目的 Event owner：按 Event 流程处理。车道 any-auto-register 的 Event 归各自的车道会话，本会话对它们只读：不要执行，也不要 event_done。
  本会话声明的车道 any-auto-register（会话 f8e05069）由别的会话持有，本会话只读：不要执行这些 Event。owner 退出后，本会话的待办轮询会接管并唤醒你。
  本会话声明的车道 sub2api 现在没有 Event owner（只是当前快照）。轮询器通常会在几秒内取得租约并稍后唤醒本会话；收到那次唤醒后，以它为准。在那之前本会话只读，不要执行这些 Event。
  ```

  When no session holds the default lane (`lease.json`), a lane session's line
  ends with one more sentence: `默认车道现在没有 Event owner：没有车道的发件项目发来的 Event 不会唤醒任何会话；要有人处理，开一个不声明车道的会话。`
  With only lane sessions running, Events from every other sender wake nobody,
  and this is the only place that says so.

  A lane name is letters, digits, `.`, `_` and `-`; other names are ignored. A
  misspelt name is not reported: that lane never gets an Event and its sender's
  Events go to the default lane, so copy the name from `from_project`. To move
  one lane's lease to your session by hand (user only; the PreToolUse hook
  blocks the agent from running it):

  ```bash
  python3 ~/.drsg-memory/tools/event-poller.py --take --lane any-auto-register
  ```

  Inside a session, ask the agent instead — "take the any-auto-register lane"
  — and it calls the MCP tool `event_take` (`lane` optional when the session
  declared one lane, or none for the default lane). It takes only a lane this
  session was started for; any other lane, or the default lane from a lane
  session, is refused and nothing is written. The previous owner turns
  read-only, and Events it was already woken for may be handled twice.

Closing is enforced, not just advised: `event_done` (MCP) and `event.py done`
refuse when the project (`CLAUDE_PROJECT_DIR`, else the current directory) has
a live owner and the caller is a different Claude Code process, and write
nothing. With no live owner, or from a plain shell (no Claude Code above it),
closing works as before. With lanes, the owner checked is the owner of the
Event's lane, and the refusal names it (`Event owner of <project> lane <lane>`).
An Event addressed to another project is refused too, from a plain shell as
well, so a wrong key closes nothing (`refused: <key> is addressed to <project>,
not to <this one>`); the sender cannot close what it sent either. `force` skips both checks.
Inside an agent session, closing an event must use the
MCP tool `event_done` (or `event_done force=true` when taking over). Running
`event.py done` via Bash inside sessions is blocked by the PreToolUse hook. Outside
sessions, humans can close an event from a shell:

```bash
python3 ~/.drsg-memory/tools/event.py done <event-key> --force
```

This does not stop a non-owner from editing code; it stops a second session
from finishing the same to-do.

## Running an agent for each Event (`event-runner.py`)

For agents without kit hooks ([set-up](../README.md#other-agents-opencode-and-any-other-with-mcp)).
It uses the poller above with itself as the session: it holds the lease while it runs, does
nothing while another live session has it, and gives it back on Ctrl-C or SIGTERM. One
command runs at a time; an Event is announced once, a handoff still open after
`EVENT_POLL_RENUDGE` seconds once more.

```bash
python3 ~/.drsg-memory/tools/event-runner.py /path/to/project -- opencode run --standalone --auto
python3 ~/.drsg-memory/tools/event-runner.py /path/to/project --minutes 120 -- opencode run --standalone   # default: stop a run after 60
DRSG_EVENT_LANES=docs python3 ~/.drsg-memory/tools/event-runner.py /path/to/project -- opencode run --standalone
```

## StopFailure notice (`stop-failure-notify.py`)

A turn that ends in an API error — model unavailable, rate limit, failed auth —
leaves the session idle, and nothing wakes it: Claude Code ignores a
`StopFailure` hook's exit code and output, so the poller cannot restart the
work. `setup.sh` registers this script as a second, ordinary `StopFailure` hook
next to the poller (skip both with `--no-event-poller`). It returns one
`terminalSequence`: the window title becomes `Claude stopped: <project> (<error>)`,
plus a desktop notification (OSC 9 for iTerm2 / Windows Terminal / WezTerm,
OSC 777 for Ghostty / urxvt / Warp) and a bell. Claude Code emits it only in an
interactive session whose interface is on screen.

Try it by hand — the output is the JSON Claude Code would receive:

```bash
echo '{"error":"rate_limit","error_details":"429 Too Many Requests"}' \
  | python3 ~/.drsg-memory/tools/stop-failure-notify.py
```

To keep the hook registered but silent, start Claude Code with the variable set:

```bash
DRSG_STOP_FAILURE_NOTIFY_DISABLED=1 claude
```

## Textual tool call stop guard (`textual-tool-call-guard.py`)

`setup.sh` registers this script as a global `Stop` hook in `~/.claude/settings.json` (skip with `--no-textual-tool-call-guard`). When a model outputs tool calls purely as textual markup (e.g. `<mcp__tool_name>{"arg": "value"}</mcp__tool_name>` or `<Bash>{"command": "..."}</Bash>`) without structured `tool_use` blocks, Claude Code treats it as a completed turn. This hook blocks completion via `{"decision": "block", "reason": "..."}` and prompts the model to reissue the call as a real tool call.

- Re-running `setup.sh` is required to register the hook on previously deployed machines.
- Multi-call outputs or regular prose mentioning tags are allowed without blocking.
- To disable at runtime:

```bash
DRSG_STOP_TEXTUAL_TOOL_CALL_GUARD_DISABLED=1 claude
```

## Reviewer-assistance Stop guard (`reviewer-assist-stop-guard.py`)

The reminder requires an explicit pending action such as `I need reviewer help` or `需要审核方代跑`, not merely a denial/tool name or a discussion of the hook. Code examples, quotations, hypothetical/negated requests, past/resolved items and waiting only for a verdict do not trigger it. Clauses are checked separately so an old or user-only item cannot hide a new reviewer request. This is a conservative heuristic, not natural-language or permission enforcement. It recognizes the exact direct tool names `mcp__drsg-events__event_post` and `functions.mcp__drsg-events__event_post`, plus one `multi_tool_use.parallel` layer through `tool_uses[].recipient_name`. A recognized attempt since the last real user input suppresses reminders even if the attempt failed; this is not proof of successful delivery and never requires retrying a denied call. `isMeta: true` notifications and tool results do not reset the turn. Event status is not queried, and closing an Event never grants a permanent exemption for future requests.

`setup.sh` always registers this script as a synchronous global `Stop` hook in `~/.claude/settings.json`, including when the existing optional global hooks are disabled. It blocks only when reviewer-controlled work is holding up the session; it does not send Events. The hook inspects a bounded tail of the active transcript and, on a match, asks the session to send a reviewer-assistance `kind="handoff"` Event with the blocked step, exact requested reviewer action, current tree, and original denial/error text. The reviewer replies with a `kind="handoff"` Event whose summary starts `协助完成：`; this request does not authorize user-only decisions. There is no opt-out flag. Re-run `setup.sh` when upgrading to install the hook, then restart Claude Code sessions.

## Sensitive file read guard (`sensitive-file-read-guard.py`)

`setup.sh` registers this script as a global `PreToolUse` hook with matcher `Bash|Read|Grep` (skip with `--no-sensitive-read-guard`). It denies whole-file reads of files that may hold credentials (`.mcp.json`, `~/.claude.json`, `.claude/settings*.json`, env files including `.drsg/env` and `~/.drsg-memory/env`, `.netrc`, private keys) and allows structure-only reads such as `jq '.mcpServers | keys' .mcp.json`, `jq -r '.hooks[][] | .hooks[].command' ~/.claude/settings.json` and `grep -c KEY config.env`, plus the top-level `permissions`, `autoMode` and `statusLine` blocks of a settings file (`jq -r '.permissions.allow[]?' ~/.claude/settings.json`). Any parse error lets the call through. Full rules are in the top-level README.

```bash
DRSG_SENSITIVE_READ_GUARD_DISABLED=1 claude
```

## Reviewed scripts only (`ego-script-guard.py`)

What it does and how to have a script approved: [README](../README.md#reviewed-scripts-only-ego-script-guardpy). `setup.sh` always registers it as a global `PreToolUse` hook with matcher `mcp__.*ego_script_start`, and `--audit` reports when it is missing. `codex-hook.py`, `agy-hook.py` and `dsh-hook.py` ask it through `review()` in `hook_run.py`, in every directory. Codex refuses at `PreToolUse` and gets its yes at `PermissionRequest`, because there an `allow` before the tool does not spare the question.

It takes the SHA-256 of `source` and of `source` with a newline at the end, and reads the Events of this project that have `scripts_reviewed`. Only those whose `from_path` is the reviewer in `~/.drsg-memory/commit-auth.json` count, open or closed, and the newest one that names the sum decides; of the same second, a withdrawal does. The daemon and its token come from `~/.drsg-memory/env` alone: the session could change the project's `.drsg/env`. An error, a time-out or a missing setting is a refusal.

```bash
echo '{"tool_name": "mcp__robotgo-ego-script__ego_script_start", "tool_input": {"source": "x"}, "cwd": "'"$PWD"'"}' \
  | python3 ~/.drsg-memory/tools/ego-script-guard.py
```

## Single-tool reminder (`single-tool-streak.py`)

`setup.sh` also registers this script as a global `PostToolUse` hook in
`~/.claude/settings.json` (skip with `--no-streak-hint`). After each tool call
it reads the tail of the session transcript; when the last three model replies
each made exactly one call and that call was `Read`, `Edit` or `Write`, it adds
one line to the model's context:

```text
最近几轮都只发了一个调用。下一步如果有几处互不依赖的修改或读取，在同一轮里一起发；改完跑测试的那一步照旧单独发。
```

After a later successful tool call, the same hook can also diagnose a failed
`Edit` whose error is `String to replace not found`: if removing one leading tab
from each tab-prefixed line in `old_string` makes it match the current file
exactly once, it adds a hint like this (without quoting the anchor or file
contents):

```text
Edit anchor may have one extra leading tab in path/to/file: Read's line-number separator tab is not indentation; remove one leading tab per line and retry.
```

A later successful `Edit` or `Write` to that file, a different error, zero or
multiple matches, or an unreadable/missing file suppresses this diagnostic. Both
reminders fail open and never block a tool call. To keep the hook registered but
silent, disable both reminders by exporting this variable before starting Claude
Code:

```bash
export DRSG_SINGLE_TOOL_STREAK_DISABLED=1
claude
```

## Permission guard (`permission-guard.py`)

Opt-in. Nothing is written until you ask for it, either through `setup.sh`
(`--permission-guard DIR`, `--reviews-dir DIR`, `--prune-broad`, `--self-commit`) or by running
the tool directly. It has two scopes:

- **Project** (`--project DIR`): writes `DIR/.claude/settings.local.json` only —
  `DIR/.claude/settings.json` may be tracked by git and is never touched.
  It adds `ask` rules for `git commit` / `git push` in every spelling sessions
  use (`git`, `rtk git`, `/usr/bin/git`; bare, with `-C DIR`, with `-c k=v`) and
  for `gh pr create`. An ask rule wins over an allow rule, so a broad
  `Bash(rtk git *)` already in the file can no longer commit or push without
  asking. It also adds narrow `allow` rules for read-only git, the modern-go
  guideline script and four verification tools — `affected-tests.py`,
  `completeness-guard.py`, `check-docs.py`, `check-no-machine-paths.py` — run
  as `python3 <path>` from the tools dir (absolute and `~/` spellings) and,
  when the project has them, from its own `tools/` (relative and absolute):
  auto mode keeps narrow rules and settles them without a classifier call. The
  repo copy is allowed even after the session edits it; nothing compares it
  with git. Re-run `apply --project DIR` after upgrading to pick the new rules
  up. Broad interpreter rules such as
  `Bash(python3 *)` — dropped by auto mode, allow-everything outside it — are
  reported; `--prune-broad` removes them. With `--self-commit` the `git commit`
  ask rules are left out and any this tool wrote before are removed (rules you
  wrote yourself are kept); `git push` and `gh pr create` still ask, and
  `check --self-commit` reports a leftover commit ask rule as drift. Nothing
  else is ever removed.
- **User** (`--user --reviews-dir DIR`): writes the `autoMode` block of
  `~/.claude/settings.json` (or `$CLAUDE_CONFIG_DIR/settings.json`), the only
  place Claude Code reads it from. Three prose rules tell the auto-mode
  classifier that a script under DIR may run once the agent has written an
  exact copy under `/tmp` with a Write call — the classifier sees tool inputs,
  not tool output, so a `cat` does not count — and that receipt files may be
  written there. Each entry starts with `(drsg-harness-kit permission-guard)`;
  hand-written copies of the same rules are replaced, everything else is kept.
  `--self-commit` adds a fourth rule: a local `git commit` of the files the
  session changed, on the checked-out branch, without amending pushed history
  or `--no-verify`, is allowed without asking; push, tags, releases and PRs are
  never covered. Re-running `apply --user` without the flag keeps it;
  `--no-self-commit` removes it.

```bash
# project scope; re-running adds nothing
python3 ~/.drsg-memory/tools/permission-guard.py apply --project /path/to/project
python3 ~/.drsg-memory/tools/permission-guard.py apply --project /path/to/project --prune-broad
python3 ~/.drsg-memory/tools/permission-guard.py check --project /path/to/project   # exit 1 on drift
python3 ~/.drsg-memory/tools/permission-guard.py remove --project /path/to/project
python3 ~/.drsg-memory/tools/permission-guard.py apply --project /path/to/project --self-commit
python3 ~/.drsg-memory/tools/permission-guard.py check --project /path/to/project --self-commit
python3 ~/.drsg-memory/tools/permission-guard.py apply --project /path/to/project --no-self-commit

# user scope
python3 ~/.drsg-memory/tools/permission-guard.py apply --user --reviews-dir /path/to/workspace/reviews
python3 ~/.drsg-memory/tools/permission-guard.py check --user --reviews-dir /path/to/workspace/reviews
python3 ~/.drsg-memory/tools/permission-guard.py remove --user
python3 ~/.drsg-memory/tools/permission-guard.py apply --user --reviews-dir /path/to/workspace/reviews --self-commit

# event.py somewhere else than ~/.drsg-memory/tools
python3 ~/.drsg-memory/tools/permission-guard.py apply --project /path/to/project --tools-dir /opt/drsg/tools
```

Use `--self-commit` only when your global `CLAUDE.md` lets changes that no
review covers be committed without asking; the rules only stop the prompt,
the model still follows your instructions. To switch every installed project,
run the project-scope `apply --self-commit` once per project directory.

Without `--self-commit` or `--no-self-commit`, `apply` and `check` keep the
state they find: a project that already has this tool's push ask rules but
none of its commit ask rules stays in `--self-commit` state, and a user
`autoMode` that already has the local-commit entry keeps it; `apply` then
prints `keeping --self-commit`. A project the tool has never touched still
gets the commit ask rules. Pass `--no-self-commit` to go back to asking.

Rules take effect in sessions started afterwards. `claude auto-mode config`
shows the user-scope entries the classifier will read.

The user-scope rules let the classifier treat the other files under DIR as
plain data only. A plan whose script copies a file from DIR into the
repository and then runs it — a new test script, say — is blocked as code
from external. Have the implementer write such files with Write, and let the
plan's script only check them (content with `cmp`, and the executable bit).

## Shared memory backups

Online backups export every plane while the DrSG daemon keeps running. The tool reads `DRSG_TOKEN` and `DRSG_API` from `~/.drsg-memory/env`; credentials are not command-line arguments.

```bash
python3 ~/.drsg-memory/tools/memory-backup.py backup --keep 7
python3 ~/.drsg-memory/tools/memory-backup.py drill
```

Backups live under `~/.drsg-memory/backups`. `--keep N` configures retention; the default is 7. A drill restores the newest backup to a disposable database, verifies it and removes the temporary database. It does not open the production library.

### SessionStart health warnings

SessionStart shows a terminal warning if the configured memory daemon is unreachable. This session then has no briefing, Events, or recall, and its Event list is not trustworthy until the daemon is restored. The default terminal message is:

```text
⚠ DrSG memory daemon is unreachable. This session has no briefing, Events, or recall. Restore it with: ~/.drsg-memory/tools/serve.sh start
```

Start it with:

```bash
~/.drsg-memory/tools/serve.sh start
```

The warning appears on startup, resume, and compact. If `DRSG_MEM_DIR` is set, the command uses that directory instead of `~/.drsg-memory`.

On a new startup only, when the daemon is reachable through a loopback `DRSG_API`, the hook checks the local backup directory and warns if no valid backup exists or the newest valid backup is older than the configured age. Example terminal messages:

```text
⚠ DrSG memory backup: no valid backup found. Run: python3 ~/.drsg-memory/tools/memory-backup.py backup; then python3 ~/.drsg-memory/tools/memory-backup.py drill
⚠ DrSG memory backup: latest valid backup is 10 days ago. Run: python3 ~/.drsg-memory/tools/memory-backup.py backup; then python3 ~/.drsg-memory/tools/memory-backup.py drill
```

Resolve either backup warning by running both commands manually:

```bash
python3 ~/.drsg-memory/tools/memory-backup.py backup
python3 ~/.drsg-memory/tools/memory-backup.py drill
```

`DRSG_BACKUP_MAX_AGE_DAYS` sets the age threshold in days (default `7`); set it to `0` to disable the backup check. An invalid value falls back to `7`. Set the variable in the environment inherited by Claude Code, for example `export DRSG_BACKUP_MAX_AGE_DAYS=14`. If `DRSG_MEM_DIR` is set, substitute `$DRSG_MEM_DIR/tools/...` for the default `~/.drsg-memory/tools/...` paths. The hook only checks and warns; it never starts the daemon or runs backup/drill for you.

To restore, stop the daemon first; this disconnects all active MCP sessions. Move the old `memory.drsg` directory and any `memory.drsg.bm25` / `memory.drsg.hnsw` sidecars aside. Restore refuses to overwrite an existing target, and refuses with `daemon still running` while anything still answers at `DRSG_API` — a daemon left running keeps writing to the directory you moved, and those writes would be lost:

```bash
python3 ~/.drsg-memory/tools/memory-backup.py restore --latest
~/.drsg-memory/tools/serve.sh start
```

Use the `--from` option in this code example to select an older backup:

```bash
python3 ~/.drsg-memory/tools/memory-backup.py restore --from /path/to/backup-directory
``` Restore rechecks the manifest and file hashes, remaps node IDs while preserving edge endpoints, and verifies plane counts, properties and index declarations before publishing. BM25/HNSW sidecars are rebuildable caches; the data and index declarations are restored and the caches are recreated when DrSG opens the library.

`setup.sh` does not install any scheduled task. Before upgrading DrSG or performing a large migration, manually run `backup` and then `drill`.

Cold backup is separate from online backup. It stops the daemon and disconnects every session:

```bash
DB="$HOME/.drsg-memory/memory.drsg"
SNAPSHOT="$HOME/.drsg-memory/cold-$(date -u +%Y%m%dT%H%M%SZ).drsgsnap"
"$HOME/.drsg-memory/tools/serve.sh" stop
"$HOME/.drsg-memory/bin/drsg" --db "$DB" snapshot "$SNAPSHOT"
"$HOME/.drsg-memory/tools/serve.sh" start
```

Backups live on the same disk as the library: they protect against logical damage, not against losing that disk. Copy the newest backup to another disk from time to time:

```bash
cp -a "$(ls -d ~/.drsg-memory/backups/backup-* | tail -1)" /path/on/another/disk/
```

## Operations checklist

What keeps a single-machine install healthy:

| When | Command | Healthy result |
|---|---|---|
| Daily, and before an upgrade or a large migration | `python3 ~/.drsg-memory/tools/memory-backup.py backup --keep 7` | `backup created` |
| Weekly | `python3 ~/.drsg-memory/tools/memory-backup.py drill` | `drill passed` |
| Weekly | copy the newest backup to another disk (command above) | the copy exists |
| After every kit upgrade | `python3 ~/.drsg-memory/tools/audit_deployment.py --all` | `Audit Result: PASSED` |
| A session warns the daemon is unreachable | `~/.drsg-memory/tools/serve.sh status`, then `~/.drsg-memory/tools/serve.sh start` | `running (pid …)` |

Upgrade: run `backup` and `drill`, then the new bundle's `setup.sh` and `setup.sh --all-projects --bin <path to drsg>`, restart the Claude Code sessions, and run the audit. Roll back the same way from the previous release's bundle; restore a backup only when the library itself is damaged.

Daemon warnings that are not routine — the idempotent creates (`already exists`, `conflict: external key`) are filtered out:

```bash
grep WARN ~/.drsg-memory/logs/drsg.log.$(date -u +%F) \
  | grep -v -e 'already exists' -e 'conflict: external key'
```

An `unauthorized` line means some client sent a token the daemon does not accept: compare the projects' `.drsg/env` with `~/.drsg-memory/env`, and look for a test or script that talks to the default address.

## Notes

- **The LLM key never leaves the server.** `digest.run` is passed the *name* of
  an environment variable; the daemon reads the value from its own process
  environment. The project's `.drsg/env` holds the name, never the value.
- **L3 is opt-in and asynchronous.** With `--l3-chat` set, `session_end`
  spawns the distillation detached, so ending a session never waits on an LLM
  call. Failures land in the project's `.drsg/l3.log`.
- **Hooks are overwritten, not merged.** A project with its own SessionStart
  hook will lose it. Back it up first.
- **One config per project.** Each `.drsg/env` is independent: different
  projects can enable L3 differently, or point at different daemons.

## Completeness guard (`completeness-guard.py`)

A generic anti-omission and delivery completeness guard for all projects.
It inspects git diffs for newly introduced user-facing names (CLI flags, environment
variables, HTTP routes, config keys) and verifies they exist in documentation.

An existing directory outside a Git repository is skipped with exit 0 and one
`WARN` line, before reading configuration or checking diffs. With `--json`, the
warning is in `advisories` in the usual JSON object; stdout stays valid JSON.
Other repository-probe errors (including a missing Git executable or inaccessible
path) retain diagnostics on stderr and exit 1; they are not successful skips.
A repository subdirectory and a `.git` file are supported. For example, run
`python3 completeness-guard.py --repo /tmp --json` from the tools directory;
when `/tmp` is outside a repository this reports the skip without Git error spam.

```bash
python3 completeness-guard.py                         # check working tree
python3 completeness-guard.py --staged                 # check staged changes (used in pre-commit)
python3 completeness-guard.py --repo /path/to/project --base origin/main
python3 completeness-guard.py --json                  # machine-readable output
```

Projects can declare `.completeness.json` (or `.drsg/completeness.json`) to turn
advisory notices into blocking pre-commit errors.

What it reads: names are taken from `.sh`, `.bash`, `.yml`, `.yaml`, `.py`,
`.go` and extension-less scripts, never from test files (`tests/`,
`*_test.go`, `test_*.py`, …); a shell option counts only as a `case` label.
Without a `docs` list it searches `README*`, `*/README*.md` and
`docs/**/*.md`.

## Resident agent-rules budget (`check-docs.py`)

`check-docs.py` reports `AE1` when the resident `claude/AGENT-EFFICIENCY.md`
exceeds 3,500 estimated tokens. From `tools/`, run it; it prints the estimate and
result:

```bash
python3 check-docs.py
```

## Affected tests (`affected-tests.py`)

Selects the tests a working-tree change can reach, so a regression run does not
have to be the whole suite. It reads `git diff <base>` plus untracked files and
prints the commands to run:

```bash
python3 ~/.drsg-memory/tools/affected-tests.py                     # working tree vs HEAD
python3 ~/.drsg-memory/tools/affected-tests.py --base <tree-or-commit> --run
python3 ~/.drsg-memory/tools/affected-tests.py --repo /path/to/project --json
python3 ~/.drsg-memory/tools/affected-tests.py --config /tmp/at.json --graph-repo my-repo
```

How it selects:

- **Go**: package level, from `go list -test`. Every test binary whose
  dependencies include a changed package runs. A non-Go file inside a package
  (testdata, `//go:embed`) counts as a change to that package. A file the build
  tags exclude is listed as ignored.
- **Rust**: crate level, from `cargo metadata --no-deps --offline`. A changed
  file selects its owning crate and every crate that path-depends on it,
  including dependencies across workspaces; Cargo lockfiles and workspace-root
  manifests select their workspace members.
- **Python**: test functions that reach a changed function or class through
  recorded `CALLS` edges in the repository's code graph (up to 6 hops), plus
  every test file whose text names a changed symbol or module. A change outside
  any function (a constant, an import) counts as a change to every function in
  that module. The graph is asked through `codegraph-router.py`, so the
  repository must be registered with `codegraph.sh install`; a
  worktree passes `--graph-repo <main checkout name>`.
- **Shell** (only when configured): test scripts whose text names a changed
  file, after adding the Python modules that import a changed module.

It answers `mode: full` with the reasons, and exits 3, instead of a smaller
selection whenever it cannot reason about the change: a dependency manifest or
`conftest.py` changed, a file no rule covers, a graph that cannot be reached, a
symbol that exists at the base but not in the graph (a stale graph), a file the
graph has no definitions for, or a code change that reaches no test at all. With
`--run` it runs the configured `full` command in that case. Without `--run` the
exit code is 0 for a selection, 3 for full and 2 for a usage or git error; with
`--run` it is 1 when a command fails.

Output, one line per item: `mode:` (`selected`, `full` or `none`), `full:`
reasons, `ignored:` paths, `run:` commands, and `why:` lines naming what
selected each test. Paste all of it into an acceptance request; the reviewer
checks the selection against the `why:` lines.

Per-repository settings live in the repository root's `affected-tests.json`
(all keys optional; `--config` points elsewhere). The legacy
`.drsg/affected-tests.json` location is still read when the root file is absent.
If both files exist, the tool exits 2 and names both paths; remove one to resolve
the ambiguity.

```json
{
  "full": "bash tests/test-all.sh",
  "always": ["make lint"],
  "full_triggers": ["tests/lib/*"],
  "ignore": ["frontend/*", "deploy/*"],
  "go": {"tags": "unit"},
  "rust": {"args": "--all-features", "exclude": ["plugins/*/component"]},
  "python": {"runner": ".venv/bin/python -m pytest"},
  "shell": {
    "tests": "tests/*.sh",
    "exclude": ["tests/test-all.sh"],
    "runner": "bash",
    "path_map": {
      "tools/templates/settings-hooks.json": ["tests/setup-reuse-token.sh"]
    }
  }
}
```

`shell.path_map` maps exact changed repository-relative paths to included shell
scripts. Each target must match `shell.tests`, must not be excluded, and must
exist; invalid mappings are configuration errors. A mapping adds its scripts and
records a `why:` line, but does not suppress full-suite triggers. `rust.args`
appends Cargo options before the selected `-p` packages; `rust.exclude` contains
glob patterns matching crate directories relative to the repository.
`always` commands run before every selection, `full_triggers` adds paths that
force the full suite, and `ignore` drops paths whose tests are outside this tool
(they are still printed as `ignored:`). When a first run reports many
`full: no rule covers …` lines for files no unit test reads (deployment files,
CI config), add them to `ignore`.

The graph is a lower bound: calls it could not resolve are not edges. The text
match covers most of that gap, and the full suite still runs before a release
(`release.sh check`). `DRSG_AFFECTED_ROUTER` points the tool at another router
module; the contract tests use it for a stub graph.

## Forbidden literals guard (`forbidden-literals-guard.py`)

Checks staged changes, commit messages, or git history for forbidden sensitive identifiers.
Does not echo matching literals in output (reports `file:line matches #index` only).
Binary files are skipped.

```bash
python3 forbidden-literals-guard.py --staged
python3 forbidden-literals-guard.py --commit-msg /path/to/COMMIT_EDITMSG
python3 forbidden-literals-guard.py --history
python3 forbidden-literals-guard.py --repo /path/to/project --list /path/to/list
```

- Target list defaults to `<project>/.drsg/forbidden-literals`.
- List file must be git-ignored and never tracked (exits 3 on violation).
- Exit codes: 0 clean or disabled, 1 forbidden literal found, 3 configuration error.
  An invalid or empty `re:` rule is a configuration error: nothing is checked, and
  the error names the list line instead of blaming the lines being committed:

  ```text
  ERROR: forbidden-literals list /path/to/project/.drsg/forbidden-literals has 1 invalid rule(s); nothing was checked. Fix the list:
    line 3: empty regex (it would match every line)
  ```
- Project opt-out: `git config --local drsg.forbiddenLiterals false`.


## Native Event relay transport gate (todo-52 A1)

This opt-in developer fixture tests the installed CLI against a local fake API,
not an LLM. It requires Linux, Python 3, and the investigated CLI binary with
SHA-256 `b73676430af12f97316a798b8371f81d640f90a58bdcb8f3ce56a835bb47df56`.
A different binary is NOT_RUN, not evidence of a fix; do not upgrade to match.

```bash
RUN_EVENT_WAKE_RELAY_NATIVE=1 bash tests/event-wake-relay-native.sh
python3 -I tests/event-wake-relay-native-mutations.py
```

The gate checks an empty async wake baseline, a synchronous Stop reply with
`stop_hook_active=true`, and a PostToolUse additionalContext reply in actual API
request bodies. The helper is synthetic: passing this gate does not accept the
future product relay, its owner checks, persistence, deduplication, or recovery.
Without the opt-in variable the shell entry prints SKIP and collects no native
evidence. Temporary HOME/config/cwd and a non-forwarding local API avoid using
real credentials or models; this is not an OS-level network sandbox. No CLI or
real settings are modified. Fixtures remain in temporary directories for audit.

Self-check controls (expected exits 1 and 2; neither is a successful mutation run):

```bash
python3 -I tests/event-wake-relay-native-mutations.py --control survivor
python3 -I tests/event-wake-relay-native-mutations.py --control broken
```

### Reliable Event replies and retry protection

For a receipt, review request or verdict, use MCP `event_reply` with the key of
an Event received by this project. The recipient is derived from that Event.
It does not close the original Event or supersede any other Event; call
`event_done` separately when appropriate. Structured commit authorizations still
require `commit_auth_post`, not this reply tool.

```json
{"event_key":"evt-incoming","summary":"Request review: synthetic change","kind":"handoff","ref":"reviews/change.md"}
```

Independent work still uses `event_post`:

```json
{"recipient":"/path/to/other-repo","summary":"Implement the agreed change","kind":"handoff"}
```

An explicit replacement uses MCP `event_post`:

```json
{"recipient":"/path/to/other-repo","summary":"Replace my earlier open request","kind":"handoff","supersedes":"evt-my-open-request"}
```

Only an explicit replacement uses `event_post` with `supersedes`: the replaced
key must be your own open Event to that same recipient, never the incoming
Event you are replying to. For replies about uncommitted code, reference the
diff/tree document; do not invent code-graph symbols or commit early for indexing.

Parameter refusals carry an `EVENT_POST_ERROR` JSON envelope with `posted=false`,
field errors and safe correction guidance. `EVENT_POST_STATUS` distinguishes a
known delivered message whose old Event could not be closed (`posted=true`)
or an identical Event already posted in the same second (`posted=true`, `error_type`
`AlreadyPosted`, `key` names it) from an uncertain outcome (`posted="unknown"`). Neither permits blind resend.
The guard stops another send on that routing chain within the same prompt even
if `supersedes` is removed; read-only `event_list` is not blocked. Reconcile the
outcome before a new user prompt resumes sending.

Once installed, `event_retry_guard.py` records only validation-field fingerprints
from `PostToolUseFailure`. The next identical mistake within the same
session/prompt is denied in `PreToolUse`, which also stops the model loop.
Correct the offending field or ask for assistance; changing only the summary
will not erase a bad reference. A new user prompt or session is isolated.
State is bounded to 128 sessions, 32 fingerprints/session and 8 KiB/session,
with a 24-hour expiry. Missing identity or unavailable/locked state emits an
explicit protection-unavailable warning; it never claims that protection worked.
No raw summary, ref, credential or session ID is stored.

This requires the updated MCP server and hook registrations; code changes alone
are not a live deployment. Deployment and restart require separate authorization.
