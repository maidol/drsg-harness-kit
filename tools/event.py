#!/usr/bin/env python3
"""Cross-agent coordination events in the memory plane.

A Fact is what an agent *learned*; an Event is what an agent wants another
agent to *do*. Both live in the memory plane, but they are read on different
paths, and deliberately so:

  * Facts go through the briefing and the per-prompt recall — ranked, lossy,
    compressed to ~18 chars. Right for knowledge, wrong for a task: a to-do
    that loses its ranking contest simply never arrives.
  * Events go through a small dedicated block at SessionStart that is bounded,
    uncompressed, and disappears the moment they are closed.

The recipient is the NOTIFY edge's target rather than a property: the graph
already models "who is this for", and the only question we ever ask is "what
is still open for this project?", which the edge answers directly.

A to-do can also carry a code-graph address — `--symbol` / `--verb`. That is
structure, not phrasing: a description written to *sound* like it wants a graph
call does not produce one (skills with an explicit must-invoke instruction fire
in 0.14% of turns here), whereas a symbol and a verb render into an imperative
line the recipient reads before touching any code.

A handoff whose summary reads like a change to a judgment (a guard, a filter,
a skip, a pause) and that is not addressed with `--verb impact` gets one line
of advice after it is posted. Advice, not a refusal: the Event is written.

Usage:
  event.py post <recipient-project-dir> <summary> [--kind handoff|notice] [--ref R]
                [--symbol KEY]... [--verb context|impact|trace]
  event.py list [<project-dir>]
  event.py done <event-key> [--force]

Config comes from the CWD's .drsg/env (DRSG_API / DRSG_PLANE / DRSG_TOKEN),
the same file the hooks read.
"""
import argparse
import hashlib
import importlib.util
import json
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import drsg_rpc

API = "http://127.0.0.1:7700/rpc"
PLANE = "memory"
# How much history `list` shows when it is not asked for one status.
LIST_CAP = 20
# How many Events one status may return. Open Events are filtered in the query
# itself: filtering after `LIMIT 20` let 20 newer closed Events push an open
# one out of every read path, and it was never delivered.
STATUS_CAP = 200
# An open Event older than this is called out where it is listed: delivered,
# never closed, it otherwise sinks out of sight (2026-10 kit, two from 10-10).
STALE_OPEN_DAYS = 7

# The code-graph verbs an Event may point at, and how many symbols each needs.
# Deliberately not the whole tool surface: a to-do says where to start looking,
# and `context` / `impact` / `trace` are the three that answer "what is this",
# "what does changing it break" and "how does A reach B".
VERBS = {"context": (1, 3), "impact": (1, 3), "trace": (2, 2)}
MAX_SYMBOLS = 3
# Same registry codegraph-router.py reads. Only consulted to name the plane;
# a repository missing from it still gets an Event, just without the hint's
# parenthetical.
GRAPHS = os.environ.get("DRSG_GRAPHS") or os.path.expanduser(
    "~/.drsg-memory/graphs")
# How many candidates a rejection quotes back. The graph caps its own list at
# 20 and does not rank it, so quoting all of them invites picking from what
# happens to be visible — the failure that once turned `plugin` into a wrapper
# in the CLI instead of the loader in dr-strange-llm.
CANDIDATE_CAP = 8


def load_env(proj_dir):
    p = os.path.join(proj_dir, ".drsg", "env")
    if os.path.exists(p):
        for line in open(p, encoding="utf-8"):
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                os.environ.setdefault(k.strip(), v.strip())


def rpc(method, params, token, timeout=5):
    out = drsg_rpc.rpc(API, token, method, params, timeout)
    if "error" in out:
        raise RuntimeError(out["error"])
    return out["result"]


def project_id(path, token):
    """The Project node for `path`, by property — never by key.

    Same reason as the hooks: digest.run has written a second node under an
    existing project's key, and every key-filtered read then silently returns
    nothing while the data sits untouched."""
    res = rpc("plane.cypher", {"plane": PLANE,
                               "query": "MATCH (p:Project) RETURN p",
                               "params": {}}, token)
    for n in res.get("nodes", []):
        if (n.get("properties") or {}).get("path") == path:
            return n.get("id")
    return None


def count_events(path, token, status=None):
    """Count Events addressed to `path`, optionally filtering by status."""
    query = "MATCH (p:Project)<-[:NOTIFY]-(e:Event) WHERE p.path = $path"
    params = {"path": path}
    if status is not None:
        query += " AND e.status = $status"
        params["status"] = status
    res = rpc("plane.cypher", {"plane": PLANE,
                               "query": query + " RETURN count(*) AS total",
                               "params": params}, token)
    rows = res.get("rows")
    if not isinstance(rows, list) or not rows:
        raise ValueError("event count query returned no rows")
    row = rows[0]
    if isinstance(row, dict):
        total = row.get("total")
    elif isinstance(row, (list, tuple)) and row:
        total = row[0]
    else:
        total = None
    if isinstance(total, bool) or not isinstance(total, int):
        raise ValueError("event count query returned a non-integer")
    return total


def fetch(path, token, status=None, limit=None):
    """Events addressed to `path`, newest first: the latest LIST_CAP of any
    status, or with `status` every one of that status up to STATUS_CAP. The
    status predicate must sit in the query, before LIMIT, or newer Events of
    other statuses crowd the ones asked for out of the window."""
    if status is None:
        if limit is None:
            limit = LIST_CAP
        if isinstance(limit, bool) or not isinstance(limit, int) or not 1 <= limit <= STATUS_CAP + 1:
            raise ValueError("event fetch limit must be an integer from 1 to %d" % (STATUS_CAP + 1))
        query = ("MATCH (p:Project)<-[:NOTIFY]-(e:Event) WHERE p.path = $path "
                 "RETURN e ORDER BY e.created_at DESC LIMIT %d" % limit)
        params = {"path": path}
    else:
        query = ("MATCH (p:Project)<-[:NOTIFY]-(e:Event) "
                 "WHERE p.path = $path AND e.status = $status "
                 "RETURN e ORDER BY e.created_at DESC LIMIT %d" % STATUS_CAP)
        params = {"path": path, "status": status}
    res = rpc("plane.cypher", {"plane": PLANE, "query": query,
                               "params": params}, token)
    return res.get("nodes", [])


def reply_line(reply_to, events, token):
    """Render the original Event's summary for a reply, without changing it."""
    if not reply_to:
        return ""
    matches = [n for n in events or []
               if n.get("external_key") == reply_to
               and "Event" in (n.get("labels") or [])]
    if len(matches) != 1:
        try:
            res = rpc("plane.cypher", {"plane": PLANE,
                "query": "MATCH (e:Event) WHERE key(e) = $key RETURN e",
                "params": {"key": reply_to}}, token)
            matches = [n for n in res.get("nodes", [])
                       if "Event" in (n.get("labels") or [])]
        except Exception:
            matches = []
    if len(matches) != 1:
        summary = "（原待办摘要不可用）"
    else:
        summary = (matches[0].get("properties") or {}).get("summary") or ""
        summary = summary[:40] if isinstance(summary, str) else ""
        if not summary:
            summary = "（原待办摘要不可用）"
    return "↳ 回复你发出的 %s：%s" % (reply_to, summary)


def plane_for(path):
    """The plane a repository answers on, or "" if it has no graph.

    Only a repository in the registry gets a name, and the name is the one
    codegraph.sh would use (`PLANE=$(basename "$REPO")`, overridable per line),
    so a to-do and the router cannot disagree about one repo.

    Unregistered means "" rather than the basename on purpose: a guessed plane
    name is not a weaker address, it is a wrong one — it sends the recipient to
    `not found: plane`, which reads exactly like a graph that is simply
    missing the symbol."""
    if not path:
        return ""
    path = os.path.abspath(os.path.normpath(split_address(path)[1]))
    try:
        with open(GRAPHS, encoding="utf-8") as fh:
            lines = fh.readlines()
    except OSError:
        return ""
    for raw in lines:
        line = raw.split("#", 1)[0].strip()
        if not line:
            continue
        parts = line.split("\t")
        if os.path.abspath(os.path.expanduser(parts[0].strip())) == path:
            if len(parts) > 1 and parts[1].strip():
                return parts[1].strip()
            return os.path.basename(path)
    return ""


def resolve_plane(target, from_path):
    """Which plane the symbols live in, when the sender did not say.

    Usually the recipient's — you hand someone work about their own code. But
    the other direction is just as common here (a repo reporting back to the
    review hub, whose symbols are the repo's), and the hub has no graph of its
    own, so falling back to the sender covers it. Both candidates are real
    registered planes; neither is invented.

    When the symbols belong to neither, the sender passes `plane` — the rule
    above is a default, and the field is what makes it correctable.

    A recipient on another machine is only looked up among the graphs shared from
    there. That it has none here says nothing about whose code this is, and the
    sender's graph would refuse, or worse accept, a name of someone else's."""
    if is_remote(target):
        return next((e["plane"] for e in _shared_graphs() if e["path"] == full_address(target)), "")
    return plane_for(target) or plane_for(from_path)


def _shared_graphs():
    router = _router()
    return router.load_remote() if router else []


def full_address(given):
    """`given` with its machine always written out, as the shared graphs are named."""
    host, path = split_address(given)
    return "%s:%s" % (host or HUB, path)


def redactor():
    """redact() of secret_redact.py, next to this file (the parked copy) or in
    templates/hooks/ (the checkout)."""
    here = os.path.dirname(os.path.abspath(__file__))
    for d in (here, os.path.join(here, "templates", "hooks")):
        path = os.path.join(d, "secret_redact.py")
        if os.path.exists(path):
            spec = importlib.util.spec_from_file_location("secret_redact", path)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            return mod.redact
    raise ValueError("secret check unavailable: secret_redact.py is missing next to "
                     "%s — re-run install.sh for this project" % __file__)


def check_secrets(summary, ref):
    """Refuse a to-do whose summary or ref carries a secret-shaped value.

    An Event is injected verbatim into another project's session and printed
    to its terminal, so a key written here leaks twice. Refused rather than
    masked: the sender rewrites it with the variable name or `<hidden>`, and
    nothing secret is ever written. Without the module, posting fails closed
    instead of skipping the check."""
    redact = redactor()
    kinds = sorted(set(redact(summary or "")[1] + redact(ref or "")[1]))
    if kinds:
        raise ValueError("refused: summary/ref looks like it carries a secret (%s). "
                         "Write the variable name or <hidden> instead of the value."
                         % ", ".join(kinds))


def check_symbols(symbols, verb):
    """Reject the two ways this field gets misused, before anything is written.

    A symbol with a space in it is prose — every language the plugins model
    produces keys without spaces (`dr_strange_llm::preprocess::Plugins::load`,
    `github.com/acme/store/internal/vault.FileService.Encrypt`) — and
    prose here means the sender put the description in the wrong field, where
    the recipient's graph call will simply miss.

    Arity is checked because `trace` without both ends is not a weaker trace,
    it is not a call at all."""
    syms = [s.strip() for s in (symbols or []) if s and s.strip()]
    if not syms:
        return [], None
    if len(syms) > MAX_SYMBOLS:
        raise ValueError("at most %d symbols — a to-do pointing at more than "
                         "that is not an address, it is a survey"
                         % MAX_SYMBOLS)
    for s in syms:
        if " " in s:
            raise ValueError("%r is not a symbol key (it has a space) — put "
                             "descriptive text in `summary`; this field is the "
                             "address the recipient's graph call uses" % s)
    verb = (verb or "context").strip()
    if verb not in VERBS:
        raise ValueError("verb must be one of %s" % ", ".join(sorted(VERBS)))
    lo, hi = VERBS[verb]
    if not lo <= len(syms) <= hi:
        raise ValueError("%s takes %s symbol(s), got %d"
                         % (verb, lo if lo == hi else "%d-%d" % (lo, hi),
                            len(syms)))
    return syms, verb


class FieldRejected(ValueError):
    def __init__(self, field, message, code="invalid_reference", action=None):
        super().__init__(message)
        # The caller is shown `action`, not the message.
        self.errors = [{"code": code, "field": field, "action": action or
                        "Correct this field or omit it if not intended; do not repeat unchanged."}]


class DeliveryIncomplete(RuntimeError):
    def __init__(self, new, old, message):
        super().__init__(message)
        self.new_key, self.old_key = new, old


class AlreadyPosted(RuntimeError):
    def __init__(self, key, message):
        super().__init__(message)
        self.key = key


def failure_report(error):
    if isinstance(error, FieldRejected):
        result = {"version": 1, "posted": False, "retryable": False, "errors": error.errors}
        return "EVENT_POST_ERROR " + json.dumps(result, ensure_ascii=False, sort_keys=True)
    result = {"version": 1, "posted": True if isinstance(error, DeliveryIncomplete) else "unknown",
              "retryable": False, "error_type": type(error).__name__}
    if isinstance(error, DeliveryIncomplete):
        result.update(key=error.new_key, unclosed=error.old_key)
    if isinstance(error, AlreadyPosted):
        result.update(posted=True, key=error.key,
                      action="This same Event is already posted under this key; do not send it again.")
    return "EVENT_POST_STATUS " + json.dumps(result, sort_keys=True)


def _post_preflight(target, sender_path, token, summary, ref, symbols, verb, plane, from_project, reply_to, supersedes):
    check_secrets(summary, ref)
    failures = []
    for field, value, check in (("reply_to", reply_to, _reply_to_source),
                                ("supersedes", supersedes, _supersedes_target)):
        if value is not None:
            try:
                check(value, target, sender_path, token)
            except FieldRejected as error:
                failures.append(error)
    try:
        symbols, verb = check_symbols(symbols, verb)
    except ValueError as error:
        failures.append(FieldRejected("symbols", str(error), "invalid_symbols"))
        symbols = []
    unverified = None
    if symbols:
        named, plane = plane, plane or resolve_plane(target, sender_path)
        try:
            symbols, unverified = verify_symbols(symbols, plane, target, named)
        except AddressRejected as error:
            telemetry(sender_path, {"event": "refused", "to": target, "from": from_project,
                      "plane": plane, "verb": verb, "symbols": symbols, "problems": error.problems})
            failures.append(error)
    if failures:
        first = failures[0]
        first.errors = [row for error in failures for row in error.errors]
        raise first
    return symbols, verb, plane, unverified


def reply(event_key, summary, kind, ref, from_path, token, to_send=lambda target: {}):
    """`to_send(target)` gives post() the files that go along, once it is known where to."""
    sender = canon_path(from_path)
    if not isinstance(event_key, str) or not event_key:
        raise FieldRejected("event_key", "event_key must name an incoming Event")
    check_secrets(event_key, "")
    result = rpc("plane.cypher", {"plane": PLANE, "query": (
        "MATCH (p:Project)<-[:NOTIFY]-(e:Event) "
        "WHERE p.path = $sender_path AND key(e) = $key RETURN e"),
        "params": {"sender_path": sender, "key": event_key}}, token)
    nodes = result.get("nodes", [])
    if len(nodes) != 1 or "Event" not in (nodes[0].get("labels") or []):
        raise FieldRejected("event_key", "event_key must uniquely identify an Event received by this project")
    properties = nodes[0].get("properties") or {}
    target = properties.get("from_path")
    if not isinstance(target, str) or not target or canon_path(target) == sender:
        raise FieldRejected("event_key", "incoming Event has no valid external sender")
    target = canon_path(target)
    if properties.get("from_project") != os.path.basename(target):
        raise FieldRejected("event_key", "incoming Event sender metadata is inconsistent")
    pid = project_id(target, token)
    if pid is None:
        raise FieldRejected("event_key", "incoming Event sender Project is missing")
    result = post(target, pid, summary, kind, ref, os.path.basename(sender), token,
                  from_path=sender, reply_to=event_key, **to_send(target))
    return report(result, target)


class AddressRejected(FieldRejected):
    """The graph had an opinion about a symbol and it was no.

    A ValueError so every existing caller keeps handling it as the operator
    error it is; the `problems` list rides along for the telemetry, which wants
    structure rather than the sentence assembled for a human."""

    def __init__(self, message, problems):
        super().__init__("symbols", message, "invalid_symbols")
        self.problems = problems


def telemetry(proj_dir, record):
    """Append one JSON line to .drsg/events_refused.jsonl.

    A refusal writes no node — correctly, since nothing was posted — and the
    consequence is that "how often does a rough name miss" is unmeasurable
    from the graph. Without this line, seeing no refusals and there being no
    refusals look the same.

    Best-effort and silent, like the recall telemetry it copies: the refusal
    has already been decided by the time this runs, and a coordination channel
    must not fail because a log file could not be opened."""
    try:
        d = os.path.join(proj_dir, ".drsg")
        os.makedirs(d, exist_ok=True)
        record["ts"] = int(time.time())
        with open(os.path.join(d, "events_refused.jsonl"), "a",
                  encoding="utf-8") as f:
            f.write(json.dumps(record, ensure_ascii=False) + "\n")
    except Exception:
        pass


def _router():
    """codegraph-router.py, wherever this copy of the tooling lives.

    Same two-place search the router itself does for codegraph.sh, plus the
    repository layout where the router sits one directory up. Importing it is
    free — it guards its own `main()` — and reusing it means one implementation
    of the MCP transport, the registry and the lazy daemon start rather than a
    second one drifting quietly out of step."""
    here = os.path.dirname(os.path.abspath(__file__))
    for d in (here, os.path.dirname(here),
              os.path.expanduser("~/.drsg-memory/tools")):
        path = os.path.join(d, "codegraph-router.py")
        if os.path.exists(path):
            spec = importlib.util.spec_from_file_location(
                "codegraph_router", path)
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            return mod
    return None


def _entry_for_plane(router, plane, target="", named=None):
    """The graph called `plane`. When the sender did not name it, it is that of a
    recipient on another machine; a name the sender wrote is looked for on this
    machine first, which is how one says "mine" when both have a graph of that name."""
    found = [e for e in router.load_registry() if e["plane"] == plane]
    theirs = [e for e in found if not named and is_remote(target) and e["path"] == full_address(target)]
    return next(iter(theirs + found), None)


def graph_elsewhere(target, plane, named=None):
    """`machine:/path` of the graph when it is not on the recipient's machine, where
    the plane's name alone would lead to another repository's; else ""."""
    router = _router() if plane else None
    entry = _entry_for_plane(router, plane, target, named) if router else None
    if entry is None:
        return ""
    where = entry["path"] if entry.get("machine") else "%s:%s" % (local_host() or HUB, entry["path"])
    return "" if where.split(":")[0] == full_address(target).split(":")[0] else where


def _classify(text, symbol):
    """Read `describe`'s answer. -> (canonical_key, candidates, missing).

    The graph answers in three shapes and only one of them is an address:
    a definition line `KEY  Kind  path:line`, an ambiguity listing candidates,
    or `no symbol matches`. Parsing text is not lovely, but the verbs live only
    in the MCP layer — there is no structured surface underneath to ask
    instead (`/rpc` has 36 methods and none of them is `describe`)."""
    lines = [ln for ln in text.splitlines() if ln.strip()]
    # The router prefixes every answer with `# <repo> · plane <plane>`.
    lines = [ln for ln in lines if not ln.startswith("# ")]
    if not lines:
        return None, [], True
    head = lines[0]
    if head.startswith("no symbol matches"):
        return None, [], True
    if "is ambiguous" in head and symbol in head:
        cands = [ln.split()[0] for ln in lines[1:] if ln.split()]
        # Real keys before `?::path::name` ones. Those are UnresolvedRef nodes
        # — where the parser gave up — so they are in the plane but are not
        # addresses anyone can act on, and letting them eat the cap hides the
        # candidates that are.
        cands.sort(key=lambda c: c.startswith("?::"))
        return None, cands[:CANDIDATE_CAP], False
    return head.split()[0], [], False


def verify_symbols(symbols, plane, target="", named=None):
    """Resolve every symbol against the plane it claims to live in.

    The point of doing it HERE rather than leaving it to the recipient: the
    sender is the one who currently knows what it means, and a to-do whose
    address misses turns into `no symbol matches` in someone else's session —
    a sentence indistinguishable from the graph genuinely not modelling it.

    Returns `(canonical_symbols, unverified_reason)`. A reason means the graph
    could not be consulted at all (no such plane registered, daemon will not
    start, tooling absent); the to-do still goes out, because a coordination
    channel that fails closed on the graph's availability is worse than one
    that delivers an unchecked address and says so. A symbol the graph HAS an
    opinion about and rejects raises instead — that is not availability, that
    is a wrong address, and it is cheapest to fix now."""
    if not symbols:
        return symbols, None
    if not plane:
        if is_remote(target):
            return symbols, ("no graph of %s is shared with this machine; pass `plane` when "
                             "the symbols are in a graph listed here" % target)
        return symbols, "no plane to check against"
    router = _router()
    if router is None:
        return symbols, "codegraph-router.py not installed"
    entry = _entry_for_plane(router, plane, target, named)
    if entry is None:
        return symbols, "plane %r is not in %s" % (plane, GRAPHS)

    canonical, problems = [], []
    for s in symbols:
        try:
            text, err = router.call_upstream(entry, "describe",
                                             {"name": s, "plane": plane})
        except Exception as e:                       # availability, not verdict
            return symbols, "%s: %s" % (type(e).__name__, e)
        if err:
            return symbols, text.strip().splitlines()[-1][:200]
        key, cands, missing = _classify(text, s)
        if key:
            canonical.append(key)
        elif missing:
            problems.append({"symbol": s, "why": "missing", "candidates": []})
        else:
            problems.append({"symbol": s, "why": "ambiguous",
                             "candidates": cands})
    if problems:
        raise AddressRejected(
            "the graph does not recognise this address, so nothing was "
            "posted:\n  " + "\n  ".join(_problem_line(p, plane)
                                        for p in problems)
            + "\nNarrow it (`Type::method` usually lands in one), or drop "
              "`symbols` and describe the work in `summary` — a to-do about "
              "code that does not exist yet has no address to give.",
            problems)
    return canonical, None


def _problem_line(p, plane):
    if p["why"] == "missing":
        return "%s — no symbol matches it in plane %s" % (p["symbol"], plane)
    return "%s — ambiguous in plane %s; candidates: %s" % (
        p["symbol"], plane, ", ".join(p["candidates"]) or "(none shown)")


def graph_hint(symbols, verb, plane, verified=True, elsewhere=""):
    """The imperative line the recipient sees, rendered from the fields.

    Rendered once here rather than in each hook: there are two renderers
    (SessionStart and UserPromptSubmit) and a to-do that says one thing on a
    fresh session and another on a resumed one is worse than no hint. The
    symbols and verb are stored alongside it, so the structure — not this
    string — is what P2's resolution and any later measurement read.

    Never folded into `summary`: both renderers hard-truncate that to 80
    characters, so a symbol key put there competes with the sentence and
    usually loses its tail, which is the half that identifies it."""
    if not symbols:
        return ""
    quoted = ["`%s`" % s for s in symbols]
    body = " → ".join(quoted) if verb == "trace" else ", ".join(quoted)
    where = " (plane %s%s)" % (plane, ", repo " + elsewhere if elsewhere else "") if plane else ""
    # An address the sender could not check is still worth sending, but the
    # recipient has to be told which kind it is holding: an unchecked one that
    # misses is indistinguishable from the graph not modelling the symbol.
    doubt = "" if verified else " — sender could not verify this address"
    return "↳ graph first: %s %s%s%s" % (verb, body, where, doubt)


# Words that mark a change to a *judgment*: what is guarded, filtered,
# skipped, let through or paused. Such a change has to land on every path that
# makes the same decision. 2026-10-07: of 39 "验收不通过" verdicts, about six
# missed an entry point or a knock-on caller of exactly this kind (a sticky
# path that bypassed the list filter, a probe outside the lock that broke
# Pause), and every one of them had gone out with `context`, which shows one
# hop. Over 379 past handoffs these words matched 65, 59 of them without impact.
JUDGMENT = re.compile(r"守卫|判断|过滤|筛选|排除|跳过|拦截|放行|暂停|准入|不许|不得|"
                      r"guard|filter|exclude|skip|pause|gate", re.I)


def verb_advice(kind, summary, symbols, verb):
    """One line of advice for the sender, or "" — never a refusal.

    Only for a handoff whose summary matches JUDGMENT and that is not already
    addressed with `impact`, which lists every caller by distance. The Event
    is already written when this runs."""
    if kind != "handoff" or verb == "impact":
        return ""
    m = JUDGMENT.search(summary or "")
    if not m:
        return ""
    if not symbols:
        return ("advice: this reads like a change to a judgment (%r) — add "
                "symbols and verb=impact so the recipient lists every entry "
                "point first" % m.group(0))
    return ("advice: this reads like a change to a judgment (%r) — verb=impact "
            "lists every caller by distance; %s walks one hop" % (m.group(0), verb))


def _reply_to_source(reply_to, target, sender_path, token):
    """Validate that `reply_to` was sent by `target` to this project."""
    if not isinstance(reply_to, str) or not reply_to:
        raise FieldRejected("reply_to", "reply_to must be a non-empty Event key")
    check_secrets(reply_to, "")
    params = {"key": reply_to, "sender_path": sender_path}
    res = rpc("plane.cypher", {"plane": PLANE,
        "query": ("MATCH (p:Project)<-[:NOTIFY]-(e:Event) "
                  "WHERE p.path = $sender_path AND key(e) = $key RETURN e"),
        "params": params}, token)
    matches = res.get("nodes", [])
    if not matches:
        res = rpc("plane.cypher", {"plane": PLANE,
            "query": "MATCH (e:Event) WHERE key(e) = $key RETURN e",
            "params": {"key": reply_to}}, token)
        events = res.get("nodes", [])
        if not events or any("Event" not in (e.get("labels") or []) for e in events):
            raise FieldRejected("reply_to", "reply_to 目标 Event 不存在或不是 Event；请核对 key，或去掉 reply_to 重发。")
        own_path = (events[0].get("properties") or {}).get("from_path")
        if (len(events) == 1 and isinstance(own_path, str)
                and canon_path(own_path) == canon_path(sender_path)):
            # The commonest mistake: replying to one's own dispatch instead of
            # the recipient's receipt, whose reply_to points at that dispatch.
            replies = [n.get("external_key") for n in fetch(sender_path, token)
                       if (n.get("properties") or {}).get("reply_to") == reply_to]
            if replies:
                raise FieldRejected("reply_to",
                    "reply_to 指向的是你自己发给对方的 Event %s；reply_to 要填对方发给你、"
                    "你正在回复的那一条。对方回复它的 Event：%s。"
                    % (reply_to, ", ".join(replies[:3])))
            raise FieldRejected("reply_to",
                "reply_to 指向的是你自己发给对方的 Event %s；对方还没有发来回复它的 Event。"
                "不是在回复对方发来的单，就去掉 reply_to 重发。" % reply_to)
        raise FieldRejected("reply_to", "reply_to 目标 Event 未发给当前项目；请核对 key，或去掉 reply_to 重发。")
    if len(matches) != 1 or "Event" not in (matches[0].get("labels") or []):
        raise FieldRejected("reply_to", "reply_to 目标 Event 不唯一或不是 Event；请核对 key，或去掉 reply_to 重发。")
    props = matches[0].get("properties") or {}
    if "from_path" not in props:
        raise FieldRejected("reply_to", "reply_to 指向的 Event 是旧格式（没有 from_path），无法核对来源；请去掉 reply_to 重发，正文里写明在回复哪一条。")
    source_path = props.get("from_path")
    if (props.get("from_project") != os.path.basename(canon_path(target))
            or not isinstance(source_path, str)
            or canon_path(source_path) != canon_path(target)):
        raise FieldRejected("reply_to", "reply_to 发件方与 recipient 不匹配；请核对 key，或去掉 reply_to 重发。")


def _supersedes_target(supersedes, target, sender_path, token):
    """Validate that `supersedes` is an open Event this project sent to `target`.

    Checked before anything is written, like reply_to: a refused post must
    leave no node behind. Only the sender's own open Event to the same
    recipient qualifies, so a follow-up can never close someone else's work."""
    if not isinstance(supersedes, str) or not supersedes:
        raise FieldRejected("supersedes", "supersedes must be a non-empty Event key")
    check_secrets(supersedes, "")
    res = rpc("plane.cypher", {"plane": PLANE,
        "query": ("MATCH (p:Project)<-[:NOTIFY]-(e:Event) "
                  "WHERE p.path = $path AND key(e) = $key RETURN e"),
        "params": {"key": supersedes, "path": target}}, token)
    matches = res.get("nodes", [])
    if not matches:
        res = rpc("plane.cypher", {"plane": PLANE,
            "query": "MATCH (e:Event) WHERE key(e) = $key RETURN e",
            "params": {"key": supersedes}}, token)
        events = res.get("nodes", [])
        if not events or any("Event" not in (e.get("labels") or []) for e in events):
            raise FieldRejected("supersedes", "supersedes 目标 Event 不存在或不是 Event；请核对 key，或去掉 supersedes 重发。")
        raise FieldRejected("supersedes", "supersedes 目标 Event 不是发给 recipient 的；只能取代发给同一收件方的单。")
    if len(matches) != 1 or "Event" not in (matches[0].get("labels") or []):
        raise FieldRejected("supersedes", "supersedes 目标 Event 不唯一或不是 Event；请核对 key，或去掉 supersedes 重发。")
    props = matches[0].get("properties") or {}
    source_path = props.get("from_path")
    if not isinstance(source_path, str) or not source_path:
        raise FieldRejected("supersedes", "supersedes 指向的 Event 是旧格式（没有 from_path），无法核对是不是本项目发的；请去掉 supersedes 重发，旧单请收件方手动关。")
    if canon_path(source_path) != sender_path:
        raise FieldRejected("supersedes", "supersedes 目标 Event 不是本项目发出的；只能取代自己发出的单。")
    if props.get("status") != "open":
        raise FieldRejected("supersedes", "supersedes 目标 Event 已经是 %r，不需要取代；请去掉 supersedes 重发。"
                         % props.get("status"))


def _close_superseded(old, new, token):
    """Close `old` now that `new` is posted, and read the result back.

    The sender withdrawing its own Event is not the recipient handling it, so
    the recipient's owner lease is not consulted. A failure here never undoes
    `new`: the follow-up is already delivered, and the error names both keys."""
    try:
        node = rpc("node.update", {"plane": PLANE, "key": old,
                                   "set": {"status": "done", "done_at": int(time.time()),
                                           "superseded_by": new}}, token) or {}
    except Exception as e:
        raise DeliveryIncomplete(new, old, f"新单 {new} 已发出；旧单 {old} 没关上（{e}），请收件方手动关。") from e
    status = (node.get("properties") or {}).get("status")
    if "Event" not in (node.get("labels") or []) or status != "done":
        raise DeliveryIncomplete(new, old, f"新单 {new} 已发出；旧单 {old} 没关上（读回 status={status!r}），请收件方手动关。")
    _drop_files(node, old, token)


def _drop_files(node, key, token):
    """Delete the files of a closed Event. It is closed either way."""
    if (node.get("properties") or {}).get("attached"):
        try:
            files().remove(rpc, PLANE, key, token)
        except Exception as e:
            print(f"files of {key} not deleted: {type(e).__name__}", file=sys.stderr)


# A project on a machine that joined this daemon from elsewhere is stored as
# `<machine>:<path>` (DRSG_HOST); the daemon's own machine keeps bare paths, as
# before, and can be written `hub:<path>`. Two machines may use the same path.
MACHINE_PATH = re.compile(r"^([A-Za-z0-9][A-Za-z0-9._-]*):(/.*)$", re.S)
HUB = "hub"


def local_host():
    """This machine's name when its daemon runs elsewhere, "" on the daemon's own."""
    return os.environ.get("DRSG_HOST", "").strip()


def split_address(given):
    """(machine, path); the machine is "" for the daemon's own."""
    m = MACHINE_PATH.match(given)
    if not m:
        return "", given
    return "" if m.group(1) == HUB else m.group(1), m.group(2)


def is_remote(given):
    """True when `given` is a project on another machine than this one."""
    return split_address(given)[0] != local_host()


def address(directory):
    """How the graph stores a project directory of THIS machine."""
    host, path = local_host(), os.path.realpath(os.path.abspath(os.path.normpath(directory)))
    return "%s:%s" % (host, path) if host else path


def canon_path(path):
    """The one spelling of a stored or given project address. Symlink aliases are
    resolved on this machine only: another machine's cannot be seen from here."""
    host, path = split_address(path)
    if host == local_host():
        return address(path)
    path = os.path.normpath(path)
    return "%s:%s" % (host, path) if host else path


def find_project(given, token):
    """(address, node id) of the project `given` names; the id is None when there is
    none. On a joined machine a bare path may be its own project or one next to the
    daemon; when both exist the caller has to say which."""
    target = canon_path(given)
    pid = project_id(target, token)
    if local_host() and not MACHINE_PATH.match(given):
        own = address(given)
        own_id = project_id(own, token)
        if own_id is not None and pid is not None:
            why = "%s is a project on two machines: write %s or %s:%s" % (given, own, HUB, target)
            raise FieldRejected("recipient", why, action=why)
        if own_id is not None:
            return own, own_id
    return target, pid


def project_paths(token):
    """The address of every project in the plane."""
    res = rpc("plane.cypher", {"plane": PLANE, "query": "MATCH (p:Project) RETURN p.path",
                               "params": {}}, token)
    return [row[0] for row in res.get("rows", []) if row and isinstance(row[0], str)]


def stored_address(given, token):
    """How the graph stores the project `given` names. Only a joined machine has to look."""
    return find_project(given, token)[0] if local_host() else canon_path(given)


def known_elsewhere(target, token):
    """A hint for a recipient nobody has: projects of that name on other machines."""
    try:
        name = os.path.basename(split_address(target)[1])
        parts = [split_address(p) for p in project_paths(token) if is_remote(p)]
        found = sorted({"%s:%s" % (host or HUB, path) for host, path in parts
                        if os.path.basename(path) == name})
    except Exception:
        return ""
    return " Known on other machines: %s." % ", ".join(found[:5]) if found else ""


def has_remote_projects(token):
    """Whether a project of this daemon is on another machine. A sender there cannot
    write our `kick` file, so the poller has to look more often."""
    return bool(local_host()) or any(is_remote(p) for p in project_paths(token))


def files():
    """event_files.py, loaded only for an Event that has files."""
    import event_files
    return event_files


def post(target, pid, summary, kind, ref, from_project, token,
         symbols=None, verb=None, plane=None, from_path=None, reply_to=None,
         commit_authorization=None, supersedes=None, docs=(), candidate=None, scripts=None):
    """Create the Event, the files that go with it (event_files.py) and its NOTIFY
    edge. With files, `ref` ends with how to get them: every reader is shown it.

    Returns `{key, symbols, plane, hint, unverified, advice}` — the outcome, not just
    the key, because both callers have to report what the recipient will
    actually see: symbols resolved to their canonical keys, and whether the
    graph got to confirm them. Raises on any step that did not change the
    graph. Shared with mcp_events.py so the CLI and the MCP tool cannot drift
    on what a well-formed to-do is."""
    target = canon_path(target)
    sender_path = canon_path(from_path or address(os.getcwd()))
    named = plane
    symbols, verb, plane, unverified = _post_preflight(
        target, sender_path, token, summary, ref, symbols, verb, plane,
        from_project, reply_to, supersedes)
    ts = int(time.time())
    props = {"kind": kind, "status": "open", "summary": summary,
             "from_project": from_project, "from_path": sender_path,
             "from_session": os.environ.get("CLAUDE_SESSION_ID", ""),
             "created_at": ts}
    if commit_authorization is not None:
        required = {"tree", "parent", "target_branch", "files", "force_paths", "message"}
        if kind != "handoff":
            raise ValueError("commit authorization must be a handoff")
        if (not isinstance(commit_authorization, dict)
                or set(commit_authorization) != required):
            raise ValueError("commit authorization fields are incomplete or unexpected")
        props.update(commit_authorization)
    if scripts:   # [(name, sha256)] the reviewer approves, or withdraws without a name; read by ego-script-guard.py
        props["scripts_reviewed"] = "yes"
        for field, kept in (("scripts_approved", True), ("scripts_withdrawn", False)):
            found = [digest for name, digest in scripts if bool(name) is kept]
            if found:
                props[field] = found
        ref = "\n".join([ref] * bool(ref) + [
            "审过的脚本 %s，sha256 %s：把全文原样传给 ego_script_start，会自动放行" % (name, digest) if name else
            "撤回脚本 sha256 %s：不能再运行" % digest for name, digest in scripts])
    if docs or candidate:
        props["attached"] = len(docs) + bool(candidate)
        parts = ["附件 %d 个，先调用 event_fetch 取到本机" % len(docs)] if docs else []
        if candidate:
            parts.append(("候选 tree %s 的 diff，先调用 event_fetch 取到本机" if "diff" in candidate else
                          "候选 tree %s，调用 event_fetch 时用 repo 传本机的克隆") % candidate["tree"])
            if "diff" in candidate:     # what commit_auth_post compares with, also after the Event is closed
                props.update({"candidate_" + name: candidate[name] for name in ("tree", "parent", "files", "force_paths")})
        ref = "%s（%s）" % (ref, "；".join(parts))
    if ref:
        props["ref"] = ref
    if reply_to is not None:
        props["reply_to"] = reply_to
    if supersedes is not None:
        props["supersedes"] = supersedes
    if symbols:
        props["symbols"] = symbols
        props["verb"] = verb
        if plane:
            props["plane"] = plane
        # Recorded either way. "Checked and it resolves" and "could not check"
        # are different claims, and the recipient is entitled to know which one
        # it is holding — an unchecked address that misses looks exactly like a
        # gap in the graph.
        props["symbols_verified"] = not unverified
        props["graph_hint"] = graph_hint(symbols, verb, plane, not unverified,
                                         graph_elsewhere(target, plane, named))
    # From everything the Event says: two short receipts in one second differ only in reply_to.
    h = hashlib.sha1(json.dumps(props, sort_keys=True).encode()).hexdigest()[:6]
    key = f"evt-{os.path.basename(target)}-{ts}-{h}"
    try:
        node = rpc("node.create", {"plane": PLANE, "key": key,
                                   "labels": ["Event"], "properties": props}, token)
    except Exception as e:
        if "conflict: external key" in str(e):
            raise AlreadyPosted(key, (
                f"{key} 已经存在：同一秒内发了内容完全相同的 Event。如果是重试，"
                f"先用 event_list 确认上一条有没有发出去；确实要再发，等一秒或者改一下 summary。")) from e
        raise
    if not (node or {}).get("id"):
        raise RuntimeError(f"node.create returned no record for {key} — "
                           f"nothing was posted")
    # By id, not key: a dangling key makes edge.create fail outright, and an
    # Event with no NOTIFY edge is invisible exactly like an unlinked Fact.
    # Files first: an Event that can be read has them all.
    try:
        if docs or candidate:
            files().store(rpc, PLANE, key, docs, candidate, token)
        edge = rpc("edge.create", {"plane": PLANE, "src": key, "dst": pid,
                                   "type": "NOTIFY"}, token)
        if edge:
            edge_error = None
        else:
            edge_error = "daemon returned no edge"
    except Exception as e:
        edge = None
        edge_error = str(e)
    if not edge:
        try:
            if docs or candidate:
                files().remove(rpc, PLANE, key, token)
            deleted = rpc("node.delete", {"plane": PLANE, "key": key}, token)
            if not isinstance(deleted, dict) or not deleted.get("deleted"):
                raise RuntimeError("daemon returned no deletion record")
        except Exception as delete_error:
            raise RuntimeError(
                f"{key} 没发出去：NOTIFY 边建立失败（{edge_error}），"
                f"刚建的节点也没删掉（{delete_error}），这条 Event 读不到，删掉它之后再重发。")
        raise RuntimeError(
            f"{key} 没发出去：NOTIFY 边建立失败（{edge_error}），"
            f"已删除刚建的节点，可以直接重发。")
    kick(target)
    # New first, old second: if closing the old one fails, the recipient still
    # has the follow-up, rather than neither.
    if supersedes is not None:
        _close_superseded(supersedes, key, token)
    return {"key": key, "symbols": symbols, "plane": plane,
            "hint": props.get("graph_hint", ""), "unverified": unverified,
            "advice": verb_advice(kind, summary, symbols, verb),
            "superseded": supersedes}


def kick(target):
    """Tell a running event-poller for `target` to look now rather than at its
    next 15-minute check. Same machine only and best effort: it writes `kick`
    in the state directory event-poller.py derives for that project, and only
    if the directory exists, so a project nobody polls gets nothing written. A
    sender elsewhere, or a failed write, leaves the recipient on its interval."""
    if is_remote(target):
        return
    root = os.path.join(os.environ.get("DRSG_MEM_DIR") or
                        os.path.expanduser("~/.drsg-memory"), "poller")
    state = os.path.join(root, hashlib.sha1(
        os.path.realpath(split_address(target)[1]).encode()).hexdigest()[:12])
    try:
        if os.path.isdir(state):
            with open(os.path.join(state, "kick"), "w") as f:
                f.write(str(time.time()))
    except OSError:
        pass


def report(res, target):
    """What to print or hand back after a post. One wording for both callers."""
    out = ["posted %s to %s" % (res["key"], target)]
    if res.get("hint"):
        out.append(res["hint"])
        out.append("  (resolved against plane %s)" % res["plane"]
                   if not res["unverified"] else
                   "  ⚠ NOT checked against the graph: %s" % res["unverified"])
    if res.get("advice"):
        out.append(res["advice"])
    if res.get("superseded"):
        out.append("superseded %s: done" % res["superseded"])
    return "\n".join(out)


def cmd_post(args, token):
    target, pid = find_project(args.recipient, token)
    if pid is None:
        sys.exit(f"no Project node with path {target} — has a session ever "
                 f"started there with the memory layer installed?"
                 + known_elsewhere(target, token))
    here = address(os.getcwd())
    print(report(post(target, pid, args.summary, args.kind, args.ref,
                      os.path.basename(here), token, symbols=args.symbol,
                      verb=args.verb, plane=args.plane, from_path=here,
                      reply_to=args.reply_to,
                      supersedes=getattr(args, "supersedes", None)),
                 target))


def receipt(pr):
    """How far a to-do actually got: posted → seen → done.

    `seen_at` is written by whichever hook puts the line on someone's terminal,
    so the *sending* project can tell "never delivered" from "delivered and
    ignored". `.drsg/events_seen.json` already knew this, but it is a file in
    the recipient's working copy — the one place the sender cannot look."""
    if pr.get("status") == "done":
        return "done"
    if not pr.get("seen_at"):
        return "unseen"
    age = int(time.time()) - int(pr["seen_at"])
    for unit, n in (("d", 86400), ("h", 3600), ("m", 60)):
        if age >= n:
            return "seen %d%s ago" % (age // n, unit)
    return "seen just now"


def stale_open(events, now=None):
    """Keys of the open Events among `events` created more than
    STALE_OPEN_DAYS ago, oldest first."""
    cutoff = (now if now is not None else time.time()) - STALE_OPEN_DAYS * 86400
    # Filter before sorting: an Event whose created_at is missing or not a
    # number cannot be ordered against one that has it, and sorting the two
    # together raised TypeError and took the whole listing down (NEW-1).
    old = []
    for n in events:
        pr = n.get("properties") or {}
        c = pr.get("created_at")
        if pr.get("status") == "open" and isinstance(c, (int, float)) and c < cutoff:
            old.append((c, n.get("external_key")))
    return [k for c, k in sorted(old, key=lambda x: x[0])]


def stale_seen_handoffs(events, now=None):
    """Keys of open handoffs seen more than 24 hours ago, oldest receipt first."""
    now = now if now is not None else time.time()
    cutoff = now - 24 * 60 * 60
    old = []
    for n in events:
        props = n.get("properties") or {}
        seen_at = props.get("seen_at")
        if (props.get("kind") == "handoff" and props.get("status") == "open"
                and isinstance(seen_at, (int, float)) and not isinstance(seen_at, bool)
                and seen_at < cutoff):
            old.append((seen_at, n.get("external_key")))
    return [key for _, key in sorted(old, key=lambda row: (row[0], row[1] or "")) if key]


def stale_open_line(events):
    """Lines naming old open Events and seen handoffs that need follow-up."""
    lines = []
    keys = stale_open(events)
    if keys:
        lines.append("%d open Event%s older than %d days (act on or close): %s" % (
            len(keys), "" if len(keys) == 1 else "s", STALE_OPEN_DAYS, ", ".join(keys)))
    handoffs = stale_seen_handoffs(events)
    if handoffs:
        lines.append("%d open handoff%s seen over 24 hours ago (follow up): %s" % (
            len(handoffs), "" if len(handoffs) == 1 else "s", ", ".join(handoffs)))
    return "\n".join(lines)


def cmd_list(args, token):
    path = stored_address(args.project, token) if args.project else address(os.getcwd())
    # Every open Event, then recent history: an old open one must not hide
    # behind newer closed ones.
    events = fetch(path, token, status="open")
    keys = {n.get("external_key") for n in events}
    events += [n for n in fetch(path, token) if n.get("external_key") not in keys]
    events.sort(key=lambda n: (n.get("properties") or {}).get("created_at") or 0,
                reverse=True)
    for n in events:
        pr = n.get("properties", {})
        print("%-9s %-8s %-14s %s  %s" % (pr.get("status", "?"), pr.get("kind", "?"),
                                          receipt(pr), n.get("external_key", "?"),
                                          pr.get("summary", "")))
        if pr.get("reply_to"):
            line = reply_line(pr["reply_to"], events, token)
            if line:
                print("%-9s %s" % ("", line))
        if pr.get("supersedes"):
            print("%-9s ↳ 取代 %s" % ("", pr["supersedes"]))
        # The sender's only view of what the recipient is actually shown.
        if pr.get("graph_hint"):
            print("%-9s %s" % ("", pr["graph_hint"]))
    line = stale_open_line(events)
    if line:
        print(line)


def _proc(pid):
    """(start ticks, state letter, parent pid) of `pid` from /proc, None when gone."""
    try:
        with open("/proc/%d/stat" % pid) as f:
            rest = f.read().rsplit(")", 1)[1].split()
        return int(rest[19]), rest[0], int(rest[1])
    except (OSError, ValueError, IndexError, TypeError):
        return None


def codex_owner(argv):
    """True for a Codex process that may own Events: one started with --no-daemon,
    so its sessions share no process with other terminals. `codex exec` runs once.
    Same rule in tools/event.py and drsg_hook_common.py."""
    return "--no-daemon" in argv and not {"exec", "e", "review"} & set(argv[1:])


# Agents whose process can hold several sessions: their hook names the one that calls.
NAMED = ("dsh", "antigravity")


def many_sessions(argv):
    """True for the process of one of them, dsh or agy. Same rule in drsg_hook_common.py."""
    if argv and os.path.basename(argv[0]) == "agy":
        return True
    script = next((arg for arg in argv[1:] if not arg.startswith("-")), "")
    return bool(argv) and os.path.basename(argv[0]).startswith("node") and os.path.basename(script) == "dsh"


def named_session():
    """(pid, session id) that the hook of dsh or agy names in DRSG_AGENT_SESSION for a session
    that may own Events, else (0, None). The process is shared, so only both together identify one."""
    pid, _, sid = os.environ.get("DRSG_AGENT_SESSION", "").partition(":")
    return (int(pid), sid) if pid.isdigit() and sid else (0, None)


def _claude_process():
    """(pid, start) of the Claude Code process this call runs under — the walk
    event-poller.py makes — or (None, None) when there is none, i.e. a person
    running this from their own shell. Inside Codex it is that process when it
    may own Events, else (0, None). EVENT_POLL_OWNER_PID stands in for it
    in tests; 0 means "no Claude Code", a non-number is ignored. For a
    background session running as `.../claude/versions/<n>` the walk deliberately
    stops at its `claude bg-pty-host` (one per session, observed 2026-12-05);
    only the poller's session_process() looks at the session itself. From a hook of
    dsh or agy it is what named_session() names; anything else inside them is (0, None)."""
    if os.environ.get("DRSG_HARNESS") in NAMED:
        pid = named_session()[0]
        st = _proc(pid) if pid else None
        return (pid, st[0]) if st else (0, None)
    override = os.environ.get("EVENT_POLL_OWNER_PID")   # tests only
    if override:
        try:
            pid = int(override)
        except ValueError:
            pass
        else:
            st = _proc(pid) if pid else None
            return (pid, st[0]) if st else (None, None)
    pid = os.getppid()
    while pid > 1:
        try:
            with open("/proc/%d/cmdline" % pid, "rb") as f:
                argv = [a.decode("utf-8", "replace") for a in f.read().split(b"\0") if a]
        except OSError:
            break
        st = _proc(pid)
        if not st:
            break
        # Codex, as in the poller's owner_process(). Not (None, None): that is a person's
        # shell, which owner_refusal() lets close any Event.
        if argv and os.path.basename(argv[0]) == "codex":
            return (pid, st[0]) if codex_owner(argv) else (0, None)
        if many_sessions(argv):
            return 0, None   # a command in some session of it: which one is not known
        is_native_claude = any("claude" in os.path.basename(a) for a in argv[:2])
        is_node_claude = (
            len(argv) > 1
            and os.path.basename(argv[0]).startswith("node")
            and "/@anthropic-ai/claude-code/" in argv[1]
        )
        if is_native_claude or is_node_claude:
            if os.environ.get("DRSG_HARNESS") == "codex":
                return 0, None   # an outer session, not the one that called
            return pid, st[0]
        pid = st[2]
    return None, None


# Event lanes: one project's Events split between sessions by sender. A session
# started with DRSG_EVENT_LANES=a,b executes only Events whose from_project is
# a or b; every other Event belongs to the default lane, which is what a session
# without the variable holds. The default lane's lease keeps its old file name,
# so a project nobody declares lanes for behaves exactly as before.
LANES_ENV = "DRSG_EVENT_LANES"
BG_LANES_ENV = "DRSG_BG_LANES"
DEFAULT_LANE = "*"
LANE_RE = re.compile(r"^[A-Za-z0-9._-]+$")
GONE = ("T", "t", "Z", "X")


def poller_state(project):
    """The event-poller's state directory for `project`."""
    return os.path.join(os.environ.get("DRSG_MEM_DIR") or os.path.expanduser("~/.drsg-memory"),
                        "poller", hashlib.sha1(os.path.realpath(project).encode()).hexdigest()[:12])


def _environ_value(pid, name):
    """`name` in the environment `pid` was started with (/proc), None when unset."""
    try:
        with open("/proc/%d/environ" % pid, "rb") as f:
            items = f.read().split(b"\0")
    except (OSError, TypeError):
        return None
    prefix = (name + "=").encode()
    for item in items:
        if item.startswith(prefix):
            return item[len(prefix):].decode("utf-8", "replace")
    return None


def _lane_list(value):
    names = (value or "").split(",")
    return sorted({n.strip() for n in names if LANE_RE.match(n.strip())}) or [DEFAULT_LANE]


def process_lanes(pid):
    """Lanes of the Claude Code process `pid`; pass the caller's OWN identity
    process. A foreground one: DRSG_EVENT_LANES from ITS environment in /proc,
    so the poller, the hooks and event_done answer for the same process. A
    background one (`--bg-spare` / `--bg-pty-host`) has the background
    service's environment there, so DRSG_BG_LANES (set with `--settings`) is
    read from THIS process instead; a value equal to the service's counts as
    inherited, and any other pid as undeclared. In dsh and agy, where sessions share
    a process, the hook sets them for this one. [DEFAULT_LANE] when none."""
    if os.environ.get("DRSG_HARNESS") in NAMED:
        return _lane_list(os.environ.get(LANES_ENV))
    try:
        with open("/proc/%d/cmdline" % pid, "rb") as f:
            argv = f.read().split(b"\0")
    except (OSError, TypeError):
        return [DEFAULT_LANE]
    if os.path.basename(argv[0]) == b"codex" and _environ_value(pid, "CLAUDECODE"):
        return [DEFAULT_LANE]   # started from a Claude Code session: its lanes, not this one's
    if b"--bg-spare" not in argv and b"--bg-pty-host" not in argv:
        return _lane_list(_environ_value(pid, LANES_ENV))
    if pid != _claude_process()[0]:
        return [DEFAULT_LANE]
    own = os.environ.get(BG_LANES_ENV)
    if own == _environ_value(pid, BG_LANES_ENV):
        return [DEFAULT_LANE]
    return _lane_list(own)


def lease_name(lane):
    return "lease.json" if lane == DEFAULT_LANE else "lease.%s.json" % lane


def lane_leases(state):
    """Names of the non-default lanes that have a lease file in `state`."""
    try:
        names = os.listdir(state)
    except OSError:
        return []
    return sorted(n[len("lease."):-len(".json")] for n in names
                  if n.startswith("lease.") and n.endswith(".json")
                  and LANE_RE.match(n[len("lease."):-len(".json")]))


def live_lease(state, lane):
    """`lane`'s lease while its holder can still act on a wake-up, else None."""
    try:
        with open(os.path.join(state, lease_name(lane)), encoding="utf-8") as f:
            lease = json.load(f)
    except (OSError, ValueError):
        return None
    holder = lease.get("pid") if isinstance(lease, dict) else None
    st = _proc(holder) if isinstance(holder, int) else None
    if not st or st[0] != lease.get("start") or st[1] in GONE:
        return None
    return lease


def event_lane(state, key, from_project):
    """The lane that executes one Event. The lane that was woken for it keeps
    it while that lane still has a live owner, so a lane session starting up
    does not take an Event the default lane is already working on; otherwise
    the sender's own lane while it has a live owner; otherwise the default."""
    try:
        with open(os.path.join(state, "claims.json"), encoding="utf-8") as f:
            claimed = json.load(f).get(key)
    except (OSError, ValueError, AttributeError):
        claimed = None
    if isinstance(claimed, str) and (claimed == DEFAULT_LANE or LANE_RE.match(claimed)) \
            and live_lease(state, claimed):
        return claimed
    if isinstance(from_project, str) and LANE_RE.match(from_project) \
            and live_lease(state, from_project):
        return from_project
    return DEFAULT_LANE


def owner_refusal(project, key=None, from_project=None):
    """Why this process may not close `project`'s Events, or "" when it may.

    One session — a session id together with its Claude Code process — owns
    each lane of a project's Events: the event-poller's lease holder for that
    lane. Read from that lease, so the poller, the hooks' owner line and this
    refusal cannot disagree. Never refuses when there is no live owner (a to-do
    must stay closable) or when the caller is not a Claude Code session at all
    (a person in a shell)."""
    state = poller_state(project)
    lane = event_lane(state, key, from_project) if key else DEFAULT_LANE
    lease = live_lease(state, lane)
    if not lease:
        return ""
    holder = lease.get("pid")
    pid, start = _claude_process()
    mine = pid == holder and start == lease.get("start")
    if os.environ.get("DRSG_HARNESS") in NAMED:
        mine = mine and named_session()[1] == lease.get("session_id")
    if pid is None or mine:
        return ""
    where = "" if lane == DEFAULT_LANE else " lane %s" % lane
    return ("refused: this session is not the Event owner of %s%s (owner: session %s, "
            "pid %s). Only the owner closes this project's Events. If the user "
            "explicitly asked this session to take the Event over, retry with "
            "force (event_done force=true)."
            % (project, where, str(lease.get("session_id")).replace("session-", "", 1)[:8], holder))


def event_sender(key, token):
    """`from_project` of the Event `key`, or "" when it cannot be read."""
    try:
        res = rpc("plane.cypher", {"plane": PLANE,
            "query": "MATCH (e:Event) WHERE key(e) = $key RETURN e",
            "params": {"key": key}}, token) or {}
        nodes = res.get("nodes") or []
        if len(nodes) == 1:
            return str((nodes[0].get("properties") or {}).get("from_project") or "")
    except Exception:
        pass
    return ""


def recipient_refusal(project, key, token):
    """Why `key` is not `project`'s to close, or "" when it is. An Event without a
    recipient stays closable: no project lists it, so nobody else would."""
    rows = (rpc("plane.cypher", {"plane": PLANE,
        "query": "MATCH (p:Project)<-[:NOTIFY]-(e:Event) WHERE key(e) = $key RETURN p.path",
        "params": {"key": key}}, token) or {}).get("rows") or []
    paths, own = [row[0] for row in rows], address(project)
    if not paths or own in map(canon_path, paths):
        return ""
    return ("refused: %s is addressed to %s, not to %s; nothing was closed. Check the key. Only when the "
            "user explicitly asked to close that project's Event, retry with force (event_done force=true)."
            % (key, ", ".join(paths), own))


def close(key, token, project=None, force=False):
    """Close an Event, and report what the graph says rather than what the call
    did.

    With `project`, refuse first unless the Event is addressed to that project
    and this session owns its Events (see recipient_refusal, owner_refusal);
    `force` skips both. Nothing is written on a refusal.

    The two are not the same thing, and the difference is the whole failure mode
    this guards. An unknown key already errors here (`node.update` resolves the
    key server-side), but two neighbouring paths do not:

      * a key can resolve to the *wrong* node — digest.run has twice written a
        second node under an existing key, and `node_by_key` then answers with
        the shadow;
      * closing by hand with `MATCH (e:Event) WHERE e.key = ...` matches nothing
        and still answers `props_set: 0` with no error (use `key(e)`).

    Both leave a to-do open while telling the operator it is closed, which is
    the one report a coordination channel must never get wrong. `node.update`
    hands back the stored record, so the confirmation is already paid for — it
    just has to be read.
    """
    if project and not force:
        # Who sent it only matters once some lane has a lease; until then the
        # answer is the default lane's and costs no extra round trip.
        sender = event_sender(key, token) if lane_leases(poller_state(project)) else ""
        why = owner_refusal(project, key, sender) or recipient_refusal(project, key, token)
        if why:
            raise RuntimeError(why)
    node = rpc("node.update", {"plane": PLANE, "key": key,
                               "set": {"status": "done", "done_at": int(time.time())}},
               token) or {}
    labels = node.get("labels") or []
    status = (node.get("properties") or {}).get("status")
    if "Event" not in labels:
        raise RuntimeError(f"{key} is not an Event (labels: {labels or 'none'}) "
                           f"— a node was patched, but no to-do was closed")
    if status != "done":
        raise RuntimeError(f"{key} still reads status={status!r} after the "
                           f"update — nothing was closed")
    _drop_files(node, key, token)
    return f"{key} done"


def cmd_done(args, token):
    print(close(args.key, token,
                project=os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd(),
                force=args.force))


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("post", help="leave an event for another project")
    p.add_argument("recipient")
    p.add_argument("summary")
    p.add_argument("--kind", default="handoff", choices=["handoff", "notice"])
    p.add_argument("--ref", default="")
    p.add_argument("--reply-to", default=None, metavar="KEY",
                   help="Event key this post is replying to")
    p.add_argument("--supersedes", default=None, metavar="KEY",
                   help="your own earlier open Event to the same recipient; "
                        "closed after this one is posted")
    p.add_argument("--symbol", action="append", default=[], metavar="KEY",
                   help="code-graph symbol key the recipient should start "
                        "from; repeatable, at most %d" % MAX_SYMBOLS)
    p.add_argument("--verb", default=None, choices=sorted(VERBS),
                   help="what to ask the graph (default context)")
    p.add_argument("--plane", default=None,
                   help="plane the symbols live in; defaults to the "
                        "recipient's, then to this project's")
    p.set_defaults(fn=cmd_post)

    p = sub.add_parser("list", help="events addressed to a project")
    p.add_argument("project", nargs="?")
    p.set_defaults(fn=cmd_list)

    p = sub.add_parser("done", help="close an event by key")
    p.add_argument("key")
    p.add_argument("--force", action="store_true",
                   help="close even when this session is not the project's "
                        "Event owner (only when the user asked it to take over)")
    p.set_defaults(fn=cmd_done)

    args = ap.parse_args()
    load_env(os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd())
    global API, PLANE
    API = os.environ.get("DRSG_API", API)
    PLANE = os.environ.get("DRSG_PLANE", PLANE)
    token = os.environ.get("DRSG_TOKEN", "")
    if not token:
        sys.exit("DRSG_TOKEN missing — run from a project with .drsg/env")
    try:
        args.fn(args, token)
    except (RuntimeError, ValueError) as e:
        # A server-side rejection (unknown key, bad plane) or a malformed field
        # is an operator error, not a defect worth a traceback. Still non-zero.
        sys.exit(f"drsg: {e}")


if __name__ == "__main__":
    main()
