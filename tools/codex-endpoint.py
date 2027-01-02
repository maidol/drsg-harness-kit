#!/usr/bin/env python3
"""Use Codex with an endpoint of your own, and list its models in /model.

  codex-endpoint.py set URL [--model NAME]   e.g. http://127.0.0.1:3458/v1; asks for the API key
  codex-endpoint.py models                   read the models again: the endpoint has others, or Codex was updated
  codex-endpoint.py status                   which endpoint, does it answer, how many models
  codex-endpoint.py off                      back to the settings from before

The endpoint has to offer the Responses API. Codex never asks an endpoint for its models,
so `set` writes a list of them. Key, list and the settings from before are in
~/.codex/drsg-endpoint/; config.toml only names them. Everything is tried first: when the
endpoint does not answer, nothing is changed. Restart Codex afterwards.
"""
import argparse
import getpass
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request

import codex_config as config

PROVIDER = "drsg-endpoint"
TABLE = "model_providers." + PROVIDER
KEYS = ("model", "model_provider", "model_catalog_json")
WINDOW = 200000             # tokens, for a model whose endpoint does not say
PATTERN = "gpt-5.5"         # whose settings a model gets that Codex does not know
GATEWAY = "# BEGIN CCR managed profile"


def place(name=""):
    return os.path.join(os.path.abspath(config.codex_home()), PROVIDER, name)


def config_file():
    return os.path.join(config.codex_home(), "config.toml")


def state():
    """What `set` stored: url, and the config.toml lines from before. {} when it is off."""
    return json.loads(config.read(place("state.json")) or "{}")


# ---- the endpoint -------------------------------------------------------------
class Stay(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *_args):     # the key would go along
        return None


def near(url):
    return urllib.parse.urlsplit(url).hostname in ("127.0.0.1", "localhost", "::1")


def through_proxy(url):
    """A note when Codex would look for this machine's endpoint behind the proxy, and hang."""
    parts, proxies = urllib.parse.urlsplit(url), urllib.request.getproxies()
    if near(url) and (proxies.get(parts.scheme) or proxies.get("all")) and not urllib.request.proxy_bypass(parts.hostname):
        print("note: a proxy is set here, and Codex would ask it for %s and hang; add %s to no_proxy"
              % (parts.netloc, parts.hostname))


def ask(url, key):
    """The endpoint's models, None when it has no list of them. RuntimeError says what is wrong."""
    proxy = [urllib.request.ProxyHandler({})] if near(url) else []
    request = urllib.request.Request(url + "/models", headers={"Authorization": "Bearer " + key, "User-Agent": "codex"})
    try:
        with urllib.request.build_opener(Stay, *proxy).open(request, timeout=20) as response:
            models = json.load(response)["data"]
            found = {model["id"]: model for model in models if isinstance(model["id"], str) and model["id"]}
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403):
            raise RuntimeError("the endpoint refused the key (HTTP %d)" % exc.code)
        if exc.code in (404, 405, 501):
            return None
        raise RuntimeError("%s/models answered HTTP %d" % (url, exc.code))
    except OSError as exc:
        raise RuntimeError("no answer from %s (%s)" % (url, type(getattr(exc, "reason", exc)).__name__))
    except (ValueError, KeyError, TypeError):
        return None
    return found or None


# ---- Codex's list of models ---------------------------------------------------
def codex_models(*options):
    try:
        done = subprocess.run(["codex", "debug", "models", *options], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=30)
        return json.loads(done.stdout)["models"]
    except (OSError, ValueError, KeyError, subprocess.TimeoutExpired):
        raise RuntimeError("codex debug models gave no list; codex is not installed, or too old for this")


def catalog(found, url, previous):
    """Entries for models.json. A size that the user corrected there stays."""
    known = {model["slug"]: model for model in codex_models("--bundled")}
    pattern = known.get(PATTERN) or next(m for m in known.values() if m["visibility"] == "list")
    sizes = {model["slug"]: (model["context_window"], model["max_context_window"]) for model in previous}
    entries, guessed = [], []
    for name in sorted(found):
        entry = dict(known.get(name) or pattern)
        if name not in known:
            said = next((found[name][field] for field in ("context_length", "context_window", "max_input_tokens")
                         if isinstance(found[name].get(field), int) and found[name][field] > 0), 0)
            window, most = (said, said) if said else sizes.get(name, (WINDOW, WINDOW))
            if not said and name not in sizes:
                guessed.append(name)
            entry.update(slug=name, display_name=name, description="from " + urllib.parse.urlsplit(url).netloc,
                         context_window=window, max_context_window=most, upgrade=None, availability_nux=None,
                         service_tiers=[], additional_speed_tiers=[])
        entry.update(visibility="list", supported_in_api=True, priority=len(entries) + 1)
        entries.append(entry)
    return entries, guessed


def dump(models):
    return json.dumps({"models": models}, ensure_ascii=False, indent=1) + "\n"


def saved_models():
    return json.loads(config.read(place("models.json")) or '{"models": []}')["models"]


# ---- config.toml --------------------------------------------------------------
def top_lines(text):
    """{key: its line in config.toml, or None}"""
    lines = text.splitlines()
    found = {key: config.key_line(lines, key, 0) for key in KEYS}
    return {key: None if at is None else lines[at] for key, at in found.items()}


def put_lines(text, wanted):
    """`text` with these lines for the keys in `wanted`; None takes the key out."""
    before, lines = config.parse(text), text.splitlines()
    for key, line in reversed(list(wanted.items())):
        at = config.key_line(lines, key, 0)
        if at is not None:
            del lines[at]
        if line is not None:
            lines.insert(at or 0, line)
    after = "\n".join(lines) + "\n" if lines else ""
    parsed = config.parse(after)
    for key, line in wanted.items():
        if parsed.get(key) != (None if line is None else config.parse(line)[key]):
            raise ValueError
    if config.foreign(before, {"": wanted}) != config.foreign(parsed, {"": wanted}):
        raise ValueError
    return after


def provider(url):
    return {TABLE: {"name": urllib.parse.urlsplit(url).netloc, "base_url": url, "wire_api": "responses"},
            TABLE + ".auth": {"command": "cat", "args": [place("api.key")]}}


def edit(text, url, model):
    lines = {"model": model, "model_provider": PROVIDER, "model_catalog_json": place("models.json")}
    text = put_lines(text, {key: "%s = %s" % (key, json.dumps(value, ensure_ascii=False)) for key, value in lines.items()})
    text, yours = config.toml_edit(text, True, {}, provider(url))
    if yours:
        raise ValueError
    return text


def active(text):
    return config.parse(text).get("model_provider") == PROVIDER


# ---- commands -----------------------------------------------------------------
def store(files):
    """Write {path: text}, None removes one; afterwards Codex has to be able to read it, or all is put back."""
    before = {path: config.read(path) for path in files}
    os.makedirs(place(), mode=0o700, exist_ok=True)
    try:
        for path, text in files.items():
            config.write(path, text)
        wanted = [model["slug"] for model in saved_models()]
        if [model["slug"] for model in codex_models()] != wanted:
            raise RuntimeError("this Codex does not take the list of models; update Codex")
    except BaseException:
        for path, text in before.items():
            config.write(path, text)
        if not os.listdir(place()):
            os.rmdir(place())
        raise


def set_up(args):
    url = args.url.rstrip("/")
    parts = urllib.parse.urlsplit(url)
    if parts.scheme not in ("http", "https") or not parts.hostname or parts.username or parts.query or parts.fragment:
        return "URL is like https://host/v1, without a user name or a query"
    if parts.scheme == "http" and not near(url) and not args.plain_http:
        return "the key would cross the network unencrypted; use https, or --plain-http inside a network you trust"
    text, now = config.read(config_file()) or "", state()
    if GATEWAY in text:
        return ("claude-code-router manages a part of %s and would write over this; "
                "turn off its Codex profile first" % config_file())
    kept = config.read(place("api.key")) if now.get("url") == url else None
    hint = "API key (not shown%s): " % ("; Enter keeps the one from before" if kept else "")
    key = (getpass.getpass(hint) if sys.stdin.isatty() else sys.stdin.readline()).strip() or (kept or "").strip()
    if not re.fullmatch(r"[\x21-\x7e]+", key):
        return "no key, or one with spaces or characters that do not belong in it"
    found = ask(url, key)
    if found is None and not args.model:
        return "the endpoint has no list of models at %s/models; name one with --model" % url
    if found and args.model and args.model not in found:
        return "the endpoint has no model %s; it has: %s" % (args.model, ", ".join(sorted(found)))
    listed, found = found is not None, found or {args.model: {}}
    entries, guessed = catalog(found, url, saved_models())
    current = config.parse(text).get("model")
    model = args.model or (current if current in found else entries[0]["slug"])
    if not (now and active(text)):      # else these lines are ours already
        now = {"before": top_lines(text)}
    now["url"] = url
    store({place("api.key"): key + "\n", place("models.json"): dump(entries),
           place("state.json"): json.dumps(now, ensure_ascii=False, indent=1) + "\n",
           config_file(): edit(text, url, model)})
    print("Codex uses %s: %d model(s), %s to begin with" % (url, len(entries), model))
    tell(guessed)
    through_proxy(url)
    if not listed:
        print("note: the key was not tried, because the endpoint has no list of models")
    print("restart Codex, then choose with /model; its background server: codex app-server daemon stop")
    return ""


def tell(guessed):
    if guessed:
        print("note: the endpoint does not say how much context these take, %d is assumed: %s" % (WINDOW, ", ".join(guessed)))
        print("      correct context_window and max_context_window in %s; they are kept" % place("models.json"))


def models(_args):
    now, text = state(), config.read(config_file()) or ""
    if not now:
        return "no endpoint is set; see codex-endpoint.py set"
    if not active(text):
        return "config.toml names another model_provider now; set %s again, or off" % now["url"]
    found = ask(now["url"], (config.read(place("api.key")) or "").strip())
    old = saved_models()
    if found is None:       # one that was named with --model
        found = {model["slug"]: {} for model in old}
    entries, guessed = catalog(found, now["url"], old)
    store({place("models.json"): dump(entries)})
    print("%d model(s) from %s" % (len(entries), now["url"]))
    tell(guessed)
    default = config.parse(text).get("model")
    if default not in found:
        print("note: %s, the model Codex begins with, is not among them; choose another with /model" % default)
    print("restart Codex to see them")
    return ""


def status(_args):
    now, text = state(), config.read(config_file()) or ""
    if not now:
        return "no endpoint is set"
    if not active(text):
        return "config.toml names another model_provider now; set %s again, or off" % now["url"]
    found = ask(now["url"], (config.read(place("api.key")) or "").strip())
    print("%s: ok" % now["url"])
    through_proxy(now["url"])
    print("%d model(s) in /model, %s to begin with" % (len(saved_models()), config.parse(text).get("model")))
    if found and set(found) != {model["slug"] for model in saved_models()}:
        print("note: the endpoint has other models by now; run codex-endpoint.py models")
    return ""


def off(_args):
    now, text = state(), config.read(config_file()) or ""
    if not now:
        return "no endpoint is set"
    back = {}
    if active(text):
        back = dict(now["before"])
    elif config.parse(text).get("model_catalog_json") == place("models.json"):
        back = {"model_catalog_json": now["before"]["model_catalog_json"]}
    text = put_lines(text, back)
    text, _ = config.toml_edit(text, False, {}, provider(now["url"]))
    config.write(config_file(), text or None)
    shutil.rmtree(place())
    print("removed %s, its key and its list of models; config.toml is as it was before" % now["url"])
    print("restart Codex; its background server: codex app-server daemon stop")
    return ""


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    command = commands.add_parser("set")
    command.add_argument("url", metavar="URL", help="up to and including /v1")
    command.add_argument("--model", help="the model to begin with; needed when the endpoint has no list")
    command.add_argument("--plain-http", action="store_true", help="allow http to another machine")
    command.set_defaults(run=set_up)
    for name, run in (("models", models), ("status", status), ("off", off)):
        commands.add_parser(name).set_defaults(run=run)
    args = parser.parse_args()
    try:
        problem = args.run(args)
    except RuntimeError as exc:
        problem = str(exc)
    except ValueError:
        problem = "%s has a layout this cannot edit safely; nothing was changed" % config_file()
    if problem:
        print("ERROR: " + problem, file=sys.stderr)
    return 1 if problem else 0


if __name__ == "__main__":
    sys.exit(main())
