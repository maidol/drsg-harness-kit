#!/usr/bin/env bash
# install.sh — one-click install of the dr-strange long-term memory layer into
# a Claude Code project. Installs a GLOBAL shared daemon + this project's hooks.
#
# Usage:
#   ./install.sh [project-dir] [options]
#
#   project-dir   the target project (default: current directory)
#
# Options:
#   --bin <path|name>   drsg binary (patched; default: DRSG_MEM_BIN or `drsg`)
#   --addr <host:port>  daemon listen address (default 127.0.0.1:7700)
#   --token <t>         shared API token; installed projects reuse .drsg/env, and a
#                       new project joining a running daemon reads its env file
#   --l3-chat <url>     OpenAI-compatible chat endpoint for L3 distillation
#                       (omit/empty to disable L3)
#   --l3-key-env <v>    env var name holding the LLM key (default: the
#                       preset's own, e.g. OPENAI_API_KEY). Its VALUE is
#                       persisted into the daemon's env file only — the
#                       project .drsg/env holds just the NAME, and the var
#                       must be exported in the install environment. Leave
#                       unset with a preset: the daemon already has its key.
#   --l3-model <m>      model id (default: the provider's own)
#   --l3-reasoning <e>  reasoning_effort to send, e.g. "none" to stop a
#                       reasoning model truncating the JSON (default: unset)
#   --restart-daemon    stop any existing global daemon first (new token/addr)
#   --check             install nothing; report which installs' hooks have
#                       drifted from templates/hooks/. With no project-dir,
#                       checks every project the memory plane knows about.
#                       Exits 1 if anything drifted, so CI can call it.
#                       Note the argument order — project-dir comes FIRST:
#                         ./install.sh --check              # every install
#                         ./install.sh /path/to/proj --check  # just that one
#   --audit             install nothing; run comprehensive 5-layer deployment
#                       audit (runtime tools, global config & skills, hooks,
#                       project settings & docs, code graph).
#   --no-compact-instructions DIR  record a project opt-out without reading CLAUDE.md
#   --compact-instructions DIR     remove the opt-out and manage the CLAUDE.md block
#   --no-superpowers-docs DIR      opt out of Superpowers document archiving
#   --superpowers-docs DIR         restore Superpowers document archiving
#   --known-projects-file FILE     NUL-separated registered project paths
#   -h, --help
#
# What it does:
#   1. Ensure the global daemon is running (start if not).
#   2. Copy parameterized hook templates into <proj>/.claude/hooks/.
#   3. Write <proj>/.drsg/env (points at the daemon, project-agnostic).
#   3a. Park the Event tooling under the daemon's home, out of any checkout.
#   3b. Document the Event channel in <proj>/CLAUDE.md (sentinel-delimited,
#      refreshed on re-install; skipped if the project already explains it).
#   4. Merge SessionStart/UserPromptSubmit/SessionEnd hooks into
#      <proj>/.claude/settings.local.json, one registration at a time —
#      other tools' hooks on the same events are preserved, and re-running
#      refreshes ours in place rather than adding a second copy.
#   5. Register the drsg MCP server (project scope) at the daemon's /mcp; when
#      reusing an existing project's credential, preserve its existing entries.
#
# After install: restart Claude Code so hooks + MCP load.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATES="$SCRIPT_DIR/templates"
SERVE="$SCRIPT_DIR/serve.sh"

# The two paths this script leaves behind — the `drsg-events` command recorded
# in ~/.claude.json, and the `event.py` line written into each project's
# CLAUDE.md — outlive the run, so they must not point into a git working tree.
# These scripts are tracked on a branch: check out another one and they are
# deleted from the tree, taking the registered stdio server with them. It fails
# as a missing file at MCP startup, in a session that never mentions the branch
# switch. Durable references therefore address a copy under the daemon's own
# home, which no branch owns; step 3a puts it there.
TOOLS_DIR="${DRSG_MEM_DIR:-$HOME/.drsg-memory}/tools"

# First arg is the target project dir unless it's an option.
# `--check` needs to tell "this project" from "no project named" — with no
# argument it checks every install, not the cwd — so record which happened.
PROJECT_DIR_GIVEN=0
if [ "$#" -gt 0 ] && [[ "$1" != -* ]]; then
  mkdir -p "$1"
  PROJECT_DIR="$(cd "$1" && pwd)"; shift
  PROJECT_DIR_GIVEN=1
else
  PROJECT_DIR="$(pwd)"
fi
# Project slug = dirname; used as the Project node's external key. Recall
# addresses the project by `path`, but the key still has to resolve to a
# Project node — key-addressed writes (node.create, edge.create) go through it.
SLUG="$(basename "$PROJECT_DIR")"

BIN="${DRSG_MEM_BIN:-drsg}"
ADDR="${DRSG_MEM_ADDR:-127.0.0.1:7700}"
ADDR_FROM_CLI=0
PLANE="memory"
TOKEN=""
PRESERVE_MCP=0
L3_CHAT=""
L3_KEY_ENV=""
L3_MODEL=""
L3_REASONING=""
RESTART_DAEMON=0
CHECK_ONLY=0
AUDIT_ONLY=0
COMPACT_ACTION=""
COMPACT_PROJECT=""
SUPERPOWERS_ACTION=""
SUPERPOWERS_PROJECT=""
KNOWN_PROJECTS_FILE=""

manage_compact_instructions() {
  python3 - "$1" "$2" "$TEMPLATES/compact-instructions.md" <<'PYEOF'
import hashlib
import os
import subprocess
import sys
import tempfile

project, action, template_path = sys.argv[1:]
project = os.path.realpath(project)
config_home = os.environ.get("XDG_CONFIG_HOME") or os.path.join(
    os.path.expanduser("~"), ".config")
marker_dir = os.path.realpath(os.path.join(
    config_home, "drsg", "compact-instructions-opt-outs"))
try:
    if os.path.commonpath((project, marker_dir)) == project:
        raise ValueError("opt-out directory is inside the project")
except ValueError as exc:
    if str(exc) == "opt-out directory is inside the project":
        sys.exit("ERROR: " + str(exc))
marker = os.path.join(marker_dir, hashlib.sha256(project.encode("utf-8")).hexdigest())
if action == "off":
    os.makedirs(marker_dir, mode=0o700, exist_ok=True)
    os.chmod(marker_dir, 0o700)
    fd = os.open(marker, os.O_CREAT | os.O_WRONLY, 0o600)
    os.close(fd)
    os.chmod(marker, 0o600)
    print("   Compact instructions disabled for " + project)
    sys.exit(0)
if action == "on":
    try:
        os.unlink(marker)
    except FileNotFoundError:
        pass
if os.path.exists(marker):
    print("   Compact instructions opted out; CLAUDE.md left untouched")
    sys.exit(0)
try:
    with open(template_path, "rb") as stream:
        body = stream.read().rstrip(bytes((10, 13)))
except OSError as exc:
    sys.exit("ERROR: Compact instructions template unavailable: " + type(exc).__name__)

begin = b"<!-- BEGIN DRSG COMPACT INSTRUCTIONS -->"
end = b"<!-- END DRSG COMPACT INSTRUCTIONS -->"
newline = bytes((10,))
block = begin + newline + body + newline + end
path = os.path.join(project, "CLAUDE.md")
try:
    with open(path, "rb") as stream:
        current = stream.read()
except FileNotFoundError:
    current = b""
starts, ends = current.count(begin), current.count(end)
if starts or ends:
    start = current.find(begin)
    finish = current.find(end, start + len(begin))
    if starts != 1 or ends != 1 or finish < 0:
        print("   WARN: Compact instructions markers are malformed or repeated; CLAUDE.md left untouched")
        sys.exit(0)
    updated = current[:start] + block + current[finish + len(end):]
    result = "refreshed"
else:
    separator = b"" if not current else (
        b"" if current.endswith(bytes((10, 10))) else
        (newline if current.endswith(newline) else bytes((10, 10))))
    updated = current + separator + block + newline
    result = "added" if current else "created"
if updated != current:
    fd, temporary = tempfile.mkstemp(prefix=".CLAUDE.md.", dir=project)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(updated)
            stream.flush()
            os.fsync(stream.fileno())
        if os.path.exists(path):
            os.chmod(temporary, os.stat(path).st_mode & 0o7777)
        os.replace(temporary, path)
    finally:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass
print("   " + result + " Compact instructions block in " + path)
try:
    tracked = subprocess.run(
        ["git", "-C", project, "ls-files", "--error-unmatch", "--", "CLAUDE.md"],
        capture_output=True, timeout=5).returncode == 0
except Exception:
    tracked = False
if tracked:
    print("   NOTE: 这一段会出现在 git diff 里，需要你自己决定要不要提交。")
PYEOF
}

# The same switches apply to the AGENTS.md of a project that uses another agent.
refresh_agents() {
  local script
  for script in codex_config.py dsh_config.py agy_config.py; do
    [ -f "$TOOLS_DIR/$script" ] || continue
    python3 "$TOOLS_DIR/$script" refresh ||
      echo "   WARNING: $script refresh failed (see above)" >&2
  done
}

# Anchored on the last option rather than a line number: the header grows, and
# a stale number truncates the help text silently instead of failing.
usage() { sed -n '2,/^#   -h, --help$/p' "${BASH_SOURCE[0]}"; }

# ---- arg parsing -----------------------------------------------------------
while [ "$#" -gt 0 ]; do
  case "$1" in
    --bin) BIN="$2"; shift 2 ;;
    --addr) ADDR="$2"; ADDR_FROM_CLI=1; shift 2 ;;
    --token) TOKEN="$2"; shift 2 ;;
    --l3-chat) L3_CHAT="$2"; shift 2 ;;
    --l3-key-env) L3_KEY_ENV="$2"; shift 2 ;;
    --l3-model) L3_MODEL="$2"; shift 2 ;;
    --l3-reasoning) L3_REASONING="$2"; shift 2 ;;
    --restart-daemon) RESTART_DAEMON=1; shift ;;
    --check) CHECK_ONLY=1; shift ;;
    --audit) AUDIT_ONLY=1; shift ;;
    --no-compact-instructions) [ -z "$COMPACT_ACTION" ] && [ -z "$SUPERPOWERS_ACTION" ] || { echo "ERROR: choose only one documentation option" >&2; exit 1; }; COMPACT_ACTION=off; COMPACT_PROJECT="${2:?--no-compact-instructions needs a project path}"; shift 2 ;;
    --compact-instructions) [ -z "$COMPACT_ACTION" ] && [ -z "$SUPERPOWERS_ACTION" ] || { echo "ERROR: choose only one documentation option" >&2; exit 1; }; COMPACT_ACTION=on; COMPACT_PROJECT="${2:?--compact-instructions needs a project path}"; shift 2 ;;
    --no-superpowers-docs) [ -z "$SUPERPOWERS_ACTION" ] && [ -z "$COMPACT_ACTION" ] || { echo "ERROR: choose only one documentation option" >&2; exit 1; }; SUPERPOWERS_ACTION=off; SUPERPOWERS_PROJECT="${2:?--no-superpowers-docs needs a project path}"; shift 2 ;;
    --superpowers-docs) [ -z "$SUPERPOWERS_ACTION" ] && [ -z "$COMPACT_ACTION" ] || { echo "ERROR: choose only one documentation option" >&2; exit 1; }; SUPERPOWERS_ACTION=on; SUPERPOWERS_PROJECT="${2:?--superpowers-docs needs a project path}"; shift 2 ;;
    --known-projects-file) KNOWN_PROJECTS_FILE="${2:?--known-projects-file needs a path}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

if [ -n "$COMPACT_ACTION" ]; then
  if [ "$CHECK_ONLY" = "1" ] || [ "$AUDIT_ONLY" = "1" ] || [ "$PROJECT_DIR_GIVEN" = "1" ]; then
    echo "ERROR: compact-instructions options are standalone and take one project path" >&2
    exit 1
  fi
  [ -d "$COMPACT_PROJECT" ] || { echo "ERROR: project directory does not exist: $COMPACT_PROJECT" >&2; exit 1; }
  manage_compact_instructions "$COMPACT_PROJECT" "$COMPACT_ACTION"
  refresh_agents
  exit 0
fi

if [ -n "$SUPERPOWERS_ACTION" ]; then
  if [ "$CHECK_ONLY" = "1" ] || [ "$AUDIT_ONLY" = "1" ] || [ "$PROJECT_DIR_GIVEN" = "1" ]; then
    echo "ERROR: Superpowers documentation options are standalone and take one project path" >&2
    exit 1
  fi
  [ -d "$SUPERPOWERS_PROJECT" ] || { echo "ERROR: project directory does not exist: $SUPERPOWERS_PROJECT" >&2; exit 1; }
  python3 - "$SCRIPT_DIR" "$SUPERPOWERS_PROJECT" "$SUPERPOWERS_ACTION" "$TEMPLATES/settings-hooks.json" <<'PYEOF'
import os
import sys
sys.path.insert(0, sys.argv[1])
import superpowers_docs
project, action, hooks = sys.argv[2:]
if action == "off":
    result = superpowers_docs.set_opt_out(project, True)
else:
    result = superpowers_docs.set_opt_out(project, False)
    if result["ok"]:
        result = superpowers_docs.install_project(project, hooks_template=hooks)
if not result["settings_ok"]:
    print("WARN: project settings are invalid or could not be updated; settings left unchanged")
elif result["warning"]:
    print("WARN: Superpowers docs setup: " + (result["reason"] or "state requires review"))
else:
    print("Superpowers docs " + ("disabled" if action == "off" else "enabled"))
PYEOF
  refresh_agents
  exit 0
fi

# ---- 0. --audit: run comprehensive 5-layer deployment audit -----------------
if [ "$AUDIT_ONLY" = "1" ]; then
  AUDIT_PY="$SCRIPT_DIR/audit_deployment.py"
  if [ ! -f "$AUDIT_PY" ]; then
    AUDIT_PY="${DRSG_MEM_DIR:-$HOME/.drsg-memory}/tools/audit_deployment.py"
  fi
  AUDIT_ARGS=()
  if [ "$PROJECT_DIR_GIVEN" = "1" ]; then
    AUDIT_ARGS+=(--project "$PROJECT_DIR")
  else
    AUDIT_ARGS+=(--all)
  fi
  exec python3 "$AUDIT_PY" "${AUDIT_ARGS[@]}"
fi

# ---- 0. --check: report hook drift, install nothing -------------------------
# templates/hooks/ is canonical; every <proj>/.claude/hooks/ is a deployment,
# and `.claude/` is gitignored in the projects, so nothing about a deployment
# is under version control. Drift runs both ways: an install left behind by a
# template change, and — the case that produced this flag — a hook edited in
# place on the deployments while the template it came from sat untouched.
if [ "$CHECK_ONLY" = "1" ]; then
  HTTP_BASE="$(echo "$ADDR" | sed 's|^https\?://||')"
  if python3 - "$TEMPLATES/hooks" \
      "${DRSG_MEM_DIR:-$HOME/.drsg-memory}/env" \
      "http://$HTTP_BASE/rpc" "$PLANE" \
      "$([ "$PROJECT_DIR_GIVEN" = "1" ] && echo "$PROJECT_DIR")" "$SCRIPT_DIR" <<'PYEOF'
import hashlib, os, sys

sys.path.insert(0, sys.argv[6])
from project_registry import known_projects

tmpl_dir, daemon_env, api, plane, explicit = sys.argv[1:6]


def digest(path):
    with open(path, "rb") as fh:
        return hashlib.md5(fh.read()).hexdigest()[:8]


templates = {n: digest(os.path.join(tmpl_dir, n))
             for n in sorted(os.listdir(tmpl_dir)) if n.endswith(".py")}
if not templates:
    sys.exit(f"no hook templates under {tmpl_dir}")


if explicit:
    dirs = [explicit]
else:
    try:
        dirs = known_projects(daemon_env, api, plane)
    except Exception as e:
        sys.exit(f"cannot reach the daemon to list projects ({type(e).__name__}); "
                 "pass a project-dir to check just one")

drifted = []
for d in dirs:
    hooks = os.path.join(d, ".claude", "hooks")
    if not os.path.isdir(hooks):
        print(f"  --    {d}  (no hooks installed)")
        continue
    bad = []
    for name, want in templates.items():
        f = os.path.join(hooks, name)
        if not os.path.exists(f):
            bad.append(f"{name}: missing")
            continue
        got = digest(f)
        if got == want:
            continue
        # Which side is ahead decides the fix, and mtime is the only evidence
        # available — so report it rather than guessing a direction.
        newer = "deployment is newer" if (
            os.path.getmtime(f) > os.path.getmtime(os.path.join(tmpl_dir, name))
        ) else "template is newer"
        bad.append(f"{name}: {got} != {want}  ({newer})")
    if bad:
        drifted.append(d)
        print(f"  DRIFT {d}")
        for b in bad:
            print(f"          {b}")
    else:
        print(f"  ok    {d}")

if drifted:
    print()
    print(f"{len(drifted)} install(s) drifted. Template is newer → re-run install.sh")
    print("on that project. Deployment is newer → copy it back into")
    print(f"{tmpl_dir}/ and commit, or the next install silently reverts it.")
sys.exit(1 if drifted else 0)
PYEOF
  then exit 0; else exit 1; fi
fi

# On a machine that joined another one's daemon (remote.py), that daemon is the only
# one: its address and token come from the daemon env file, whatever .drsg/env says.
JOINED_HOST=""; PROJECT_KEY="$SLUG"; PROJECT_PATH="$PROJECT_DIR"
DAEMON_ENV="${DRSG_MEM_DIR:-$HOME/.drsg-memory}/env"
if [ -f "$DAEMON_ENV" ]; then JOINED_HOST="$(sed -n 's/^DRSG_HOST=//p' "$DAEMON_ENV" | head -1)"; fi
if [ -n "$JOINED_HOST" ]; then
  ADDR="$(sed -n 's/^DRSG_MEM_ADDR=//p' "$DAEMON_ENV" | head -1)"; ADDR_FROM_CLI=1; TOKEN=""
  PROJECT_KEY="$SLUG@$JOINED_HOST"; PROJECT_PATH="$JOINED_HOST:$(cd "$PROJECT_DIR" && pwd -P)"
fi

# Re-installing an existing project reuses its stored credential inside this
# process. It is never printed or passed as a child-process argument. Keep that
# project's daemon endpoint unless the caller explicitly overrides --addr.
if [ -z "$TOKEN" ] && [ "$ADDR_FROM_CLI" -eq 0 ] \
    && [ -z "${DRSG_MEM_ADDR:-}" ] \
    && [ -f "$PROJECT_DIR/.drsg/env" ]; then
  PROJECT_API=""
  while IFS='=' read -r name value || [ -n "${name:-}" ]; do
    case "$name" in
      DRSG_TOKEN) TOKEN="$value" ;;
      DRSG_API) PROJECT_API="$value" ;;
    esac
  done < "$PROJECT_DIR/.drsg/env"
  if [ -n "$TOKEN" ]; then
    TOKEN_FROM_PROJECT=1
    PRESERVE_MCP=1
    if [ -n "$PROJECT_API" ]; then
      ADDR="${PROJECT_API%/rpc}"
      ADDR="${ADDR#http://}"
      ADDR="${ADDR#https://}"
    fi
  fi
fi

# ---- 0. resolve + persist the L3 LLM key --------------------------------------
# L3 sends `key_env` (a NAME) to the daemon, and the daemon reads the key VALUE
# from ITS OWN environment (openai.rs build_provider). So the key value is
# persisted ONLY to the global daemon env file — BEFORE
# starting the daemon, so serve.sh exports it into the daemon process on launch.
# It is NOT written into the project .drsg/env (the hooks only pass the key NAME).
# Resolved the same way serve.sh resolves it: an install run with
# DRSG_MEM_DIR set would otherwise write the key to one file and read the
# token from another, and the self-check would fail on a working daemon.
DAEMON_ENV="${DRSG_MEM_DIR:-$HOME/.drsg-memory}/env"
L3_KEY_VALUE=""
if [ -n "$L3_CHAT" ] && [ -z "$L3_KEY_ENV" ]; then
  # A preset resolves its own key env (OPENAI_API_KEY for `openai`, and so on)
  # inside the daemon. Nothing for us to persist — but say so, because a daemon
  # started without that key fails at digest.run time, not here.
  echo "== L3 enabled with no --l3-key-env: the daemon must already carry the"
  echo "   provider's own key in its environment (see its preset)."
elif [ -n "$L3_CHAT" ]; then
  L3_KEY_VALUE="${!L3_KEY_ENV:-}"
  if [ -z "$L3_KEY_VALUE" ]; then
    echo "ERROR: --l3-chat given but '$L3_KEY_ENV' is not set in this environment." >&2
    echo "       Export it first, e.g.:  export $L3_KEY_ENV=sk-…" >&2
    echo "       or drop --l3-chat to disable L3." >&2
    exit 1
  fi
  mkdir -p "$(dirname "$DAEMON_ENV")"
  python3 - "$DAEMON_ENV" "$L3_KEY_ENV" "$L3_KEY_VALUE" <<'PYEOF'
import sys, os
path, k, v = sys.argv[1], sys.argv[2], sys.argv[3]
lines = [ln.rstrip("\n") for ln in open(path, encoding="utf-8")] if os.path.exists(path) else []
lines = [ln for ln in lines if not ln.startswith(k + "=")]
lines.append(f"{k}={v}")
with open(path, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
os.chmod(path, 0o600)
PYEOF
  echo "== persisted L3 key '$L3_KEY_ENV' into $DAEMON_ENV (daemon reads it server-side)"
fi

# ---- 1. ensure the target daemon --------------------------------------------
# Two modes:
#   * fresh daemon  — nothing answers /health at $ADDR → start one via serve.sh.
#   * join existing — something already serves $ADDR → REUSE it (this is how
#                     several projects share one daemon / one db — the whole
#                     point of "cross-project query"). We never spawn a second
#                     process on a port that's already up (native backend is
#                     one process per db; a second one would fail to lock).
#                     A re-install reuses the project's .drsg/env token. A new
#                     project joining takes the token serve.sh persisted in
#                     $DAEMON_ENV, once the running daemon accepts it; --token
#                     is needed only when that file is absent.
HTTP_BASE="$(echo "$ADDR" | sed 's|^https\?://||')"
JOINED=0
if curl -sf -m 2 "http://$HTTP_BASE/health" >/dev/null 2>&1; then
  JOINED=1
  echo "== daemon already running at $ADDR — joining (no new process started)"
  if [ -z "$TOKEN" ] && [ -f "$DAEMON_ENV" ]; then
    # Same rule as the project env above: read inside this process, never
    # printed, never a child-process argument, and the MCP entry is written
    # into the config file (PRESERVE_MCP) instead of `claude mcp add --header`.
    DAEMON_TOKEN=""
    while IFS='=' read -r name value || [ -n "${name:-}" ]; do
      if [ "$name" = "DRSG_TOKEN" ]; then DAEMON_TOKEN="$value"; fi
    done < "$DAEMON_ENV"
    if [ -n "$DAEMON_TOKEN" ]; then
      if DRSG_INSTALL_API="http://$HTTP_BASE/rpc" DRSG_INSTALL_TOKEN="$DAEMON_TOKEN" python3 - <<'PYEOF'
import json, os, sys, urllib.request
body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "db.stats", "params": {}}).encode()
req = urllib.request.Request(
    os.environ["DRSG_INSTALL_API"], data=body,
    headers={"Content-Type": "application/json",
             "Authorization": "Bearer " + os.environ["DRSG_INSTALL_TOKEN"]})
try:
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(req, timeout=5) as r:
        res = json.load(r)
except Exception as e:
    print("       (%s)" % type(e).__name__, file=sys.stderr)
    sys.exit(1)
if "result" not in res:
    print("       (%s)" % ((res.get("error") or {}).get("message") or "no result"), file=sys.stderr)
    sys.exit(1)
PYEOF
      then
        TOKEN="$DAEMON_TOKEN"
        PRESERVE_MCP=1
        echo "   using the daemon token from $DAEMON_ENV (not shown)"
      else
        echo "ERROR: the daemon at $ADDR rejected the token in $DAEMON_ENV." >&2
        echo "       That file may belong to another daemon; pass --token <its token>." >&2
        exit 1
      fi
    fi
  fi
  if [ -z "$TOKEN" ]; then
    echo "ERROR: joining a running daemon requires --token <its token>." >&2
    echo "       No DRSG_TOKEN in $DAEMON_ENV; re-running for an installed project reuses its .drsg/env credential." >&2
    exit 1
  fi
elif [ -n "$JOINED_HOST" ] && ! grep -qx 'DRSG_LOCAL=1' "$DAEMON_ENV"; then
  echo "ERROR: no answer from $ADDR; the memory daemon runs on another machine: is the SSH tunnel up?" >&2
  exit 1
else
  if [ "$RESTART_DAEMON" = "1" ]; then
    "$SERVE" stop >/dev/null 2>&1 || true
  fi
  export DRSG_MEM_BIN="$BIN" DRSG_MEM_ADDR="$ADDR"
  if [ -n "$TOKEN" ]; then export DRSG_MEM_TOKEN="$TOKEN"; fi
  echo "== ensuring global daemon ($ADDR)…"
  "$SERVE" start
  # Discover the daemon's token (serve.sh persisted it).
  DAEMON_ENV="${DRSG_MEM_DIR:-$HOME/.drsg-memory}/env"
  if [ -f "$DAEMON_ENV" ] && grep -q '^DRSG_TOKEN=' "$DAEMON_ENV"; then
    TOKEN="$(grep '^DRSG_TOKEN=' "$DAEMON_ENV" | head -1 | cut -d= -f2-)"
  fi
  if [ -z "$TOKEN" ]; then echo "ERROR: could not determine daemon token" >&2; exit 1; fi
fi
API="http://$HTTP_BASE/rpc"
MCP_URL="http://$HTTP_BASE/mcp"
# A daemon that was already running when we persisted the key was launched with
# its OLD env — the new key only reaches it on restart.
if [ "$JOINED" = "1" ] && [ -n "$L3_KEY_VALUE" ]; then
  echo ""
  echo "   NOTE: the daemon at $ADDR was already running when '$L3_KEY_ENV' was"
  echo "         persisted. If it was started before the key existed, restart it"
  echo "         so digest.run can authenticate:  tools/serve.sh restart"
fi

# ---- 1b. ensure the memory plane exists -------------------------------------
# A fresh daemon db has only the default 'startup' plane; hooks write to
# 'memory'. Create it idempotently (fails harmlessly if it already exists).
echo "== ensuring 'memory' plane…"
DRSG_INSTALL_API="$API" DRSG_INSTALL_TOKEN="$TOKEN" python3 - <<'PYEOF'
import json, os, urllib.request
body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "plane.create",
                   "params": {"name": "memory"}}).encode()
req = urllib.request.Request(
    os.environ["DRSG_INSTALL_API"], data=body,
    headers={"Content-Type": "application/json",
             "Authorization": "Bearer " + os.environ.get("DRSG_INSTALL_TOKEN", "")})
try:
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(req, timeout=5):
        pass
except Exception:
    pass
PYEOF

# ---- 2. copy hooks ----------------------------------------------------------
echo "== installing hooks into $PROJECT_DIR/.claude/hooks/"
mkdir -p "$PROJECT_DIR/.claude/hooks"
# Only set permissions on files copied from Kit templates.
for template in "$TEMPLATES/hooks/"*.py; do
  hook="$PROJECT_DIR/.claude/hooks/${template##*/}"
  cp "$template" "$hook"
  chmod +x "$hook"
done

# ---- 3. write .drsg/env -----------------------------------------------------
echo "== writing $PROJECT_DIR/.drsg/env"
mkdir -p "$PROJECT_DIR/.drsg"
cat > "$PROJECT_DIR/.drsg/env" <<EOF
DRSG_TOKEN=$TOKEN
DRSG_API=$API
DRSG_PLANE=memory
DRSG_L3_CHAT=$L3_CHAT
DRSG_L3_KEY_ENV=$L3_KEY_ENV
DRSG_L3_MODEL=$L3_MODEL
DRSG_L3_REASONING=$L3_REASONING
EOF
if [ -n "$JOINED_HOST" ]; then echo "DRSG_HOST=$JOINED_HOST" >> "$PROJECT_DIR/.drsg/env"; fi
chmod 600 "$PROJECT_DIR/.drsg/env"

# .drsg/env holds the shared API token, and .drsg/ collects telemetry besides.
# chmod 600 keeps other users out; it does nothing about `git add .`, so ignore
# the directory in any repo we install into.
if git -C "$PROJECT_DIR" rev-parse --git-dir >/dev/null 2>&1 \
    && ! git -C "$PROJECT_DIR" check-ignore -q .drsg/env 2>/dev/null; then
  echo "== adding .drsg/ to $PROJECT_DIR/.gitignore (it holds the API token)"
  printf '\n# dr-strange memory layer (API token + local telemetry)\n.drsg/\n' \
    >> "$PROJECT_DIR/.gitignore"
fi

# ---- 3.1 install git pre-commit completeness guard --------------------------
bash "$SCRIPT_DIR/install-precommit-guard.sh" "$PROJECT_DIR" "$TOOLS_DIR"

# ---- 3a. park the Event tooling outside any checkout ------------------------
# Only the files reachable from a persisted path are copied, and they travel
# together: mcp_events.py imports event.py from its own directory, so a copy of
# one alone is a server that starts and immediately dies. Installing from the
# parked copy itself is the common case and copies nothing.
if [ "$(cd "$SCRIPT_DIR" && pwd -P)" != "$(mkdir -p "$TOOLS_DIR" && cd "$TOOLS_DIR" && pwd -P)" ]; then
  echo "== parking the Event tooling in $TOOLS_DIR"
  mkdir -p "$TOOLS_DIR"
  cp -a "$SCRIPT_DIR/mcp_events.py" "$SCRIPT_DIR/event.py" "$SCRIPT_DIR/drsg_rpc.py" \
    "$SCRIPT_DIR/event_files.py" "$SCRIPT_DIR/sensitive-file-read-guard.py" "$TOOLS_DIR/"
  # event.py refuses every post without its redactor; it travels with it.
  cp -a "$SCRIPT_DIR/templates/hooks/secret_redact.py" "$TOOLS_DIR/"
  chmod +x "$TOOLS_DIR/mcp_events.py" "$TOOLS_DIR/event.py"
fi

# ---- 3b. document the Event channel in the project's CLAUDE.md --------------
# The write-memory protocol injected at session start covers Facts and says
# nothing about Events, so a model in a freshly installed project has no way to
# learn the cross-agent to-do channel exists. Teaching it here rather than in
# the protocol keeps the per-session injection at zero: CLAUDE.md is already
# loaded, and the protocol is a fixed cost paid on every single session.
#
# Sentinel-delimited so a re-install refreshes the block instead of stacking
# copies. A project that already documents Events in its own words is left
# alone — hand-written project docs outrank a generated block.
echo "== documenting the Event channel in $PROJECT_DIR/CLAUDE.md"
python3 - "$PROJECT_DIR" "$PLANE" "$TOOLS_DIR" "$TEMPLATES/cross-project-events.md" <<'PYEOF'
import hashlib
import os
import sys

proj_dir, plane, tools_dir, events_template = sys.argv[1:]
config_home = os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config")
marker = os.path.join(config_home, "drsg", "compact-instructions-opt-outs",
                      hashlib.sha256(os.path.realpath(proj_dir).encode("utf-8")).hexdigest())
if os.path.exists(marker):
    print("   Compact instructions opted out; CLAUDE.md left untouched")
    sys.exit(0)
BEGIN = "<!-- drsg-memory:events:begin -->"
END = "<!-- drsg-memory:events:end -->"

with open(events_template, encoding="utf-8") as fh:
    block = fh.read().rstrip("\n")

path = os.path.join(proj_dir, "CLAUDE.md")
existing = ""
if os.path.exists(path):
    with open(path, encoding="utf-8") as fh:
        existing = fh.read()

if BEGIN in existing and END in existing:
    head, rest = existing.split(BEGIN, 1)
    _, tail = rest.split(END, 1)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(head + block + tail)
    print("   refreshed the Event section")
elif "event.py" in existing or "NOTIFY" in existing:
    # Already explained by hand, in this project's own words and structure.
    print("   CLAUDE.md already documents Events — left untouched")
else:
    sep = "" if not existing else ("\n" if existing.endswith("\n") else "\n\n")
    with open(path, "a", encoding="utf-8") as fh:
        fh.write(sep + "\n" + block + "\n")
    print("   added the Event section" if existing else "   created CLAUDE.md with the Event section")
PYEOF
manage_compact_instructions "$PROJECT_DIR" install

# ---- 4. merge hooks into settings.local.json --------------------------------
echo "== registering hooks in $PROJECT_DIR/.claude/settings.local.json"
SETTINGS="$PROJECT_DIR/.claude/settings.local.json"
mkdir -p "$PROJECT_DIR/.claude"
HOOKS_JSON="$TEMPLATES/settings-hooks.json"
# Merged per REGISTRATION, not per event name. A dict merge keyed on
# "SessionStart" replaces the whole list, so every other tool's registration
# under that event is deleted — silently, because the old message named the
# events it merged, which reads identically whether it preserved anything or
# not. That is not hypothetical: it removed the code-graph SessionStart guard
# from all six repositories that had one, and the guard exists precisely to
# announce a dead daemon, so nothing was left to report its own absence.
python3 - "$SCRIPT_DIR" "$PROJECT_DIR" "$KNOWN_PROJECTS_FILE" "$HOOKS_JSON" <<'PYEOF'
import sys
sys.path.insert(0, sys.argv[1])
import superpowers_docs
project, known_projects, hooks_template = sys.argv[2:]
result = superpowers_docs.install_project(
    project, known_projects or None, hooks_template=hooks_template)
if not result["settings_ok"]:
    print("   WARN: project settings are invalid or could not be updated; settings left unchanged")
else:
    hooks = result.get("hooks") or {}
    if hooks.get("added"):
        print("   registered:", ", ".join(hooks["added"]))
    if hooks.get("refreshed"):
        print("   refreshed: ", ", ".join(hooks["refreshed"]))
    if hooks.get("deduped"):
        print("   removed %d duplicate registration(s) of our own hooks" % len(hooks["deduped"]))
    foreign = hooks.get("foreign") or []
    print("   left untouched:", ", ".join(foreign) if foreign else "(no other hooks on these events)")
    if result["reason"] == "project-name-conflict":
        print("   WARN: Superpowers docs disabled for duplicate project basename")
    elif result["reason"] == "registry-unavailable":
        print("   WARN: project registry unavailable; continuing with this project only")
    elif result["reason"] == "reviewer-inactive":
        print("   WARN: Superpowers docs inactive; reviewer configuration unavailable")
    elif result["reason"] == "opted-out":
        print("   Superpowers docs opted out; managed rule and allow left untouched")
    elif result["warning"]:
        print("   WARN: Superpowers docs state requires review")
PYEOF

# Every installed project gets the exact current Event tool permissions.
python3 "$SCRIPT_DIR/workflow_permissions.py" apply --project "$PROJECT_DIR"

# ---- 5. register MCP ---------------------------------------------------------
echo "== registering MCP server 'drsg' (project scope) at $MCP_URL"
if [ "$PRESERVE_MCP" = "1" ]; then
  # Claude Code stores MCP registrations in ~/.claude.json, or inside the
  # moved config directory when CLAUDE_CONFIG_DIR is set. Check both project
  # scope and user scope without reading or printing any credential values.
  if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
    CLAUDE_JSON_PATH="$CLAUDE_CONFIG_DIR/.claude.json"
  else
    CLAUDE_JSON_PATH="$HOME/.claude.json"
  fi
  if CLAUDE_JSON_PATH="$CLAUDE_JSON_PATH" python3 - "$PROJECT_DIR" <<'PYEOF'
import json, os, sys
path, project = os.environ["CLAUDE_JSON_PATH"], sys.argv[1]
try:
    with open(path, encoding="utf-8") as f:
        cfg = json.load(f)
except (OSError, ValueError):
    cfg = {}
servers = set((cfg.get("mcpServers") or {}).keys())
servers.update((((cfg.get("projects") or {}).get(project) or {}).get("mcpServers") or {}).keys())
sys.exit(0 if "drsg" in servers else 1)
PYEOF
  then
    echo "   preserving existing drsg MCP registration"
  else
    # `claude mcp add --header` would put the token in argv (ps, shell history),
    # so write the same local-scope entry into the config file directly. The
    # token travels in the environment; the file is replaced atomically with
    # its mode kept (0600 when new). A file that is not JSON is left alone.
    if CLAUDE_JSON_PATH="$CLAUDE_JSON_PATH" DRSG_INSTALL_TOKEN="$TOKEN" \
        python3 - "$PROJECT_DIR" "$MCP_URL" <<'PYEOF'
import json, os, stat, sys, tempfile
path = os.path.realpath(os.environ["CLAUDE_JSON_PATH"])
project, url = sys.argv[1:3]
entry = {"type": "http", "url": url,
         "headers": {"Authorization": "Bearer " + os.environ["DRSG_INSTALL_TOKEN"]}}
try:
    with open(path, encoding="utf-8") as f:
        cfg = json.load(f)
    mode = stat.S_IMODE(os.stat(path).st_mode)
except FileNotFoundError:
    cfg, mode = {}, 0o600
except (OSError, ValueError) as e:
    sys.exit("%s is not readable JSON (%s)" % (path, type(e).__name__))
try:
    servers = cfg.setdefault("projects", {}).setdefault(project, {}).setdefault("mcpServers", {})
    servers["drsg"] = entry
except AttributeError:
    sys.exit("%s does not have the expected projects/mcpServers shape" % path)
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".claude.json.")
try:
    os.fchmod(fd, mode)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2)
        f.write("\n")
    os.replace(tmp, path)
except BaseException:
    if os.path.exists(tmp):
        os.unlink(tmp)
    raise
with open(path, encoding="utf-8") as f:
    if json.load(f)["projects"][project]["mcpServers"].get("drsg") != entry:
        sys.exit("%s did not keep the drsg entry" % path)
PYEOF
    then
      echo "   drsg MCP registered for this project in $CLAUDE_JSON_PATH (token written to the file only, not shown)"
    else
      echo "   WARN: could not write the drsg MCP registration (see the line above); install.sh --audit will report it."
      echo "         Fix the file, then re-run setup for $PROJECT_DIR."
    fi
  fi

  if command -v claude >/dev/null 2>&1; then
    # drsg-events carries no credential, so refresh it every time; this also
    # repairs registrations that point at a runtime tools path that moved.
    (cd "$PROJECT_DIR" && claude mcp remove drsg-events --scope local) >/dev/null 2>&1 || true
    (cd "$PROJECT_DIR" && claude mcp add --scope local drsg-events \
      -- python3 "$TOOLS_DIR/mcp_events.py" "$PROJECT_DIR") >/dev/null 2>&1 \
      && echo "   MCP registered: drsg-events (event_post / event_list / event_done)" \
      || echo "   WARN: could not register drsg-events — run it manually:
       (cd $PROJECT_DIR && claude mcp add --scope local drsg-events -- python3 $TOOLS_DIR/mcp_events.py $PROJECT_DIR)"
  else
    echo "   WARN: 'claude' not found — register drsg-events manually:"
    echo "     (cd $PROJECT_DIR && claude mcp add --scope local drsg-events -- python3 $TOOLS_DIR/mcp_events.py $PROJECT_DIR)"
  fi
elif command -v claude >/dev/null 2>&1; then
  # `--scope local` binds to the CURRENT cwd's project — so run the add from
  # inside the target project, or it lands on the caller's project instead.
  # HTTP transport uses `--header` (the `-H` short flag is WebSocket-only in
  # claude 2.x); `--header` is also the canonical form the docs show for HTTP.
  # A previous install may have registered 'drsg' pointing at an OLD daemon;
  # claude mcp add fails if the name already exists. Remove first (ignore if
  # absent), then add — this makes re-install (e.g. re-pointing at a shared
  # daemon) idempotent.
  (cd "$PROJECT_DIR" && claude mcp remove drsg --scope local) >/dev/null 2>&1 || true
  (cd "$PROJECT_DIR" && claude mcp add --scope local --transport http drsg "$MCP_URL" \
    --header "Authorization: Bearer $TOKEN") >/dev/null 2>&1 \
    && echo "   MCP registered (claude mcp add)" \
    || echo "   WARN: claude mcp add failed — run it manually:"
  echo "     (cd $PROJECT_DIR && claude mcp add --scope local --transport http drsg $MCP_URL --header 'Authorization: Bearer <token>')"

  # The to-do channel as tools, in its own stdio process. Kept out of drsg-mcp
  # on purpose: Event / NOTIFY are memory-layer conventions on top of a
  # soft-schema graph, and the engine that does not know what a Fact is should
  # not learn what an Event is. The project dir travels as argv because a
  # stdio server's cwd is the client's, not the project's. The command is the
  # parked copy from step 3a, never "$SCRIPT_DIR" — see the note there.
  (cd "$PROJECT_DIR" && claude mcp remove drsg-events --scope local) >/dev/null 2>&1 || true
  (cd "$PROJECT_DIR" && claude mcp add --scope local drsg-events \
    -- python3 "$TOOLS_DIR/mcp_events.py" "$PROJECT_DIR") >/dev/null 2>&1 \
    && echo "   MCP registered: drsg-events (event_post / event_list / event_done)" \
    || echo "   WARN: could not register drsg-events — run it manually:
     (cd $PROJECT_DIR && claude mcp add --scope local drsg-events -- python3 $TOOLS_DIR/mcp_events.py $PROJECT_DIR)"
else
  echo "   WARN: 'claude' not found — register MCP manually:"
  echo "     (cd $PROJECT_DIR && claude mcp add --scope local --transport http drsg $MCP_URL --header 'Authorization: Bearer <token>')"
  echo "     (cd $PROJECT_DIR && claude mcp add --scope local drsg-events -- python3 $TOOLS_DIR/mcp_events.py $PROJECT_DIR)"
fi

# ---- 6. post-install self-check -----------------------------------------------
# Catches SILENT failures — the very thing that broke a production install once:
# a L3-digest `Key` node squatting the Project key made every hooks' WHERE
# key(p)=$proj query return nothing while install.sh still printed success.
# Verifies: daemon reachable · memory plane present · key=SLUG resolves to a
# Project node · a temp Fact is readable through the exact hook query.
echo "== post-install self-check…"
SELFCHECK="$(DRSG_INSTALL_TOKEN="$TOKEN" python3 - "$API" "$PLANE" "$PROJECT_KEY" "$PROJECT_PATH" <<'PYEOF'
import json, os, sys, time, urllib.request
api, plane, slug, proj_dir = sys.argv[1:5]
token = os.environ.get("DRSG_INSTALL_TOKEN", "")
def rpc(method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    req = urllib.request.Request(api, data=body, headers={
        "Content-Type": "application/json", "Authorization": "Bearer " + token})
    host = urllib.parse.urlsplit(api).hostname or ""
    if host in ("localhost", "::1") or host.startswith("127."):
        # urllib would hand even 127.0.0.1 to http_proxy, token included.
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    else:
        opener = urllib.request.build_opener()
    with opener.open(req, timeout=5) as r:
        res = json.load(r)
    if "result" not in res:
        # Without this the caller sees KeyError('result') and has nothing to
        # act on; the daemon's own message names the problem (a bad token, say).
        raise RuntimeError((res.get("error") or {}).get("message") or res)
    return res["result"]
ok = True
out = []
# 1. daemon + plane
try:
    rpc("db.stats", {}); out.append("   ✓ daemon reachable")
except Exception as e:
    out.append("   ✗ daemon unreachable: %s" % e); ok = False
try:
    def plane_names():
        p = rpc("plane.list", {})
        return [x.get("name") for x in p] if isinstance(p, list) else []
    if plane not in plane_names():
        try:
            rpc("plane.create", {"name": plane})
        except Exception:
            pass
    if plane in plane_names():
        out.append("   ✓ plane '%s' present" % plane)
    else:
        out.append("   ✗ plane '%s' missing — hooks will write into nowhere" % plane); ok = False
except Exception as e:
    out.append("   ✗ plane check failed: %s" % e); ok = False
# 2. key collision guard: key=SLUG must resolve to a Project node
try:
    rpc("node.create", {"plane": plane, "key": slug, "labels": ["Project"],
                        "properties": {"path": proj_dir}})
except Exception:
    pass  # already exists — resolved below
try:
    n = rpc("node.get", {"plane": plane, "key": slug}) or {}
except Exception:
    n = {}
if "Project" in n.get("labels", []):
    out.append("   ✓ key '%s' → Project node (no collision)" % slug)
elif n:
    out.append("   ✗ key '%s' is squat by %s — some node already owns it. Rename or "
               "delete it: the key-addressed writes (node.create, edge.create by key) "
               "land on the wrong node." % (slug, n.get("labels")))
    ok = False
else:
    out.append("   ✗ key '%s' not found after create — node.create failed?" % slug); ok = False
# 3. end-to-end: write a temp Fact, read it via the exact hook query, delete it
try:
    key = "install-selfcheck-%d" % int(time.time())
    rpc("node.create", {"plane": plane, "key": key, "labels": ["Fact"],
                        "properties": {"kind": "self-check", "summary": "install self-check, deleted immediately"}})
    rpc("edge.create", {"plane": plane, "src": key, "dst": slug, "type": "ABOUT"})
    res = rpc("plane.cypher", {"plane": plane,
        "query": "MATCH (p:Project)<-[:ABOUT]-(f:Fact) WHERE p.path = $path RETURN f LIMIT 500",
        "params": {"path": proj_dir}})
    hit = any(n.get("external_key") == key for n in res.get("nodes", []))
    rpc("node.delete", {"plane": plane, "key": key})  # cascade removes its ABOUT edge
    if hit:
        out.append("   ✓ recall: temp Fact readable via the hooks' own query")
    else:
        out.append("   ✗ recall: temp Fact NOT visible — hooks will recall no memory"); ok = False
except Exception as e:
    out.append("   ✗ recall roundtrip failed: %s" % e); ok = False
print("\n".join(out))
print("RESULT=%s" % ("PASS" if ok else "FAIL"))
PYEOF
)"
echo "$SELFCHECK" | grep -v '^RESULT='
if echo "$SELFCHECK" | grep -q '^RESULT=FAIL'; then
  echo ""
  echo "⚠️  SELF-CHECK FAILED — memory layer installed but NOT working." >&2
  echo "    The hooks will silently fail (key collision / daemon down / plane missing)." >&2
  echo "    Fix the items above, then re-run: $0 $PROJECT_DIR" >&2
  echo "    See tools/README.md for troubleshooting." >&2
  exit 1
else
  echo "   ✓ self-check PASSED — memory layer verified end-to-end"
fi

# ---- done --------------------------------------------------------------------
cat <<EOF

✅ dr-strange memory layer installed into $PROJECT_DIR
   daemon: $ADDR (token in $DAEMON_ENV)
   hooks:  $PROJECT_DIR/.claude/hooks/ (SessionStart/UserPromptSubmit/SessionEnd)
   config: $PROJECT_DIR/.drsg/env
   MCP:    drsg @ $MCP_URL (project scope)
   L3:     $(if [ -n "$L3_CHAT" ]; then echo "enabled via $L3_CHAT"; else echo "DISABLED (no --l3-chat)"; fi)

NEXT: restart Claude Code in this project. SessionStart will inject the memory
briefing + protocol; you'll get the 'drsg' MCP tools (plane: memory); sessions
auto-record on start/end and distill via L3 when configured.
EOF
