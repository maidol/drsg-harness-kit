#!/usr/bin/env bash
# The `ss` lookups must read the whole table. Leaving at the first match closes
# the pipe while ss may still be writing; under pipefail that SIGPIPE ended the
# SessionStart hook with exit 141 and no output, at random. The fake ss puts the
# match first and more than one pipe buffer after it, so it happens every time.
set -u
unset DRSG_EVENT_LANES CLAUDE_PROJECT_DIR
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${CODEGRAPH_SCRIPT:-$HERE/../tools/codegraph.sh}"
TMP="$(mktemp -d)"
holder=""
cleanup() {
  [ -n "$holder" ] && kill "$holder" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
pass=0; fail=0
check() {
  if [ "$1" = ok ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $2"; fi
}

for name in held free; do
  mkdir -p "$TMP/$name/graph.drsg"
  git -C "$TMP/$name" init -q
  printf '%s\n' '{"mcpServers":{"drsg-watch":{"url":"http://127.0.0.1:7999/mcp","headers":{"Authorization":"Bearer abc123"}}}}' > "$TMP/$name/.mcp.json"
done
: > "$TMP/held/graph.drsg/LOCK"
sleep 300 3<"$TMP/held/graph.drsg/LOCK" &
holder=$!
# A daemon that is up was started by this script, so its state directory exists.
mkdir -p "$TMP/state/drsg/codegraph/held-$(printf %s "$TMP/held" | sha256sum | cut -c1-8)"

mkdir "$TMP/bin"
# The same pid listens twice: only the first address may be reported.
cat > "$TMP/bin/ss" <<EOF
#!/usr/bin/env bash
echo 'LISTEN 0 128 127.0.0.1:7999 *:* users:(("drsg",pid=$holder,fd=9))'
echo 'LISTEN 0 128 127.0.0.1:7998 *:* users:(("drsg",pid=$holder,fd=10))'
exec seq -f 'LISTEN 0 128 127.0.0.1:1%.0f *:* users:(("other",pid=1,fd=3))' 1 20000
EOF
printf '#!/bin/sh\necho "{}"\n' > "$TMP/bin/curl"
chmod +x "$TMP/bin/ss" "$TMP/bin/curl"

run() {
  PATH="$TMP/bin:$PATH" XDG_STATE_HOME="$TMP/state" DRSG_CODE_BIN=/bin/false \
    timeout 60 bash "$SCRIPT" "$1" --dir "$TMP/$2" 2>&1
}

# pid -> address, on the path the SessionStart hook takes.
out="$(run hook held)"; rc=$?
[ "$rc" -eq 0 ] && check ok "" || check bad "hook rc=$rc: $out"
case "$out" in '{"systemMessage":'*"plane held is served"*) check ok "" ;; *) check bad "hook did not get as far as its doctor report: $out" ;; esac

out="$(run start held)"; rc=$?
[ "$rc" -eq 0 ] && [ "$out" = "already running (pid $holder) on 127.0.0.1:7999 — use restart to move it" ] \
  && check ok "" || check bad "start on a held database rc=$rc: $out"

# address -> pid.
out="$(run start free)"; rc=$?
case "$rc:$out" in
  "1:ERROR: 127.0.0.1:7999 is already taken by pid $holder ("*) check ok "" ;;
  *) check bad "start on a taken port rc=$rc: $out" ;;
esac

echo "PASS $pass/$((pass + fail))"
[ "$fail" -eq 0 ]
