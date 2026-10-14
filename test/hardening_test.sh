#!/usr/bin/env bash
# Verifies the mailbox stays intact under concurrent delegates, that `wt clean`
# never destroys a result nobody has read, and that bad invocations produce a
# `wt:` message on stderr rather than a raw bash error on stdout.
# Runs wt against a stubbed `herdr` in a sandboxed repo — no Herdr needed.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WT_SRC="${WT_SRC:-$(dirname "$HERE")/wt}"
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
pass=0; fail=0

ok() { # label condition-desc
  if [ "$2" = 1 ]; then pass=$((pass+1)); printf '  ok   %s\n' "$1"
  else fail=$((fail+1)); printf '  FAIL %s\n' "$1"; fi
}
eq() { [ "$1" = "$2" ] && echo 1 || echo 0; }

# --- stub herdr -------------------------------------------------------------
BIN="$ROOT/bin"; mkdir -p "$BIN"
cat > "$BIN/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 ${2:-}" in
  "agent list")   echo '{"result":{"agents":[]}}' ;;
  "agent get")    [ "${HERDR_ALL_GONE:-0}" = 1 ] && exit 1
                  grep -qx "$3" "$HERDR_LIVE" 2>/dev/null || exit 1
                  echo '{"result":{"agent":{"agent_status":"idle"}}}' ;;
  "tab create")   echo '{"result":{"root_pane":{"pane_id":"p1"},"tab":{"tab_id":"tab1"}}}' ;;
  "agent start")  printf '%s\n' "$3" >> "$HERDR_LIVE" ;;
  # Name every task id delegate might claim, so its "did the prompt land?" grep
  # is satisfied on the first tick however many delegations the test makes.
  "agent read")   for i in $(seq 1 60); do printf 't%s.md ' "$i"; done; echo ;;
  *) ;;
esac
exit 0
STUB
chmod +x "$BIN/herdr"

# mktemp wrapper: records the template wt asks for. A temp file outside .wt/ can
# land on another filesystem, which turns the record swap into copy+unlink
# instead of an atomic rename — readers then see a half-written file.
REAL_MKTEMP=$(command -v mktemp)
cat > "$BIN/mktemp" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "\$MKTEMP_LOG"
exec "$REAL_MKTEMP" "\$@"
STUB
chmod +x "$BIN/mktemp"

# --- sandbox ----------------------------------------------------------------
sandbox() {
  rm -rf "$ROOT/repo" "$ROOT/home"
  mkdir -p "$ROOT/repo" "$ROOT/home/.config"
  git -C "$ROOT/repo" init -q
  export HOME="$ROOT/home" XDG_CONFIG_HOME="$ROOT/home/.config"
  export HERDR_ENV=1 HERDR_WORKSPACE_ID=ws1 HERDR_PANE_ID=p0
  export WT_SUBMIT_DELAY=0
  export PATH="$BIN:/usr/bin:/bin"
  unset HERDR_PLUGIN_ROOT WT_BIN_DIR WT_LINK HERDR_BIN_PATH HERDR_ALL_GONE
  export HERDR_LIVE="$ROOT/repo/live" MKTEMP_LOG="$ROOT/mktemp.log"
  : > "$HERDR_LIVE"; : > "$MKTEMP_LOG"
  cd "$ROOT/repo"
}

echo "-- concurrent delegates keep every record --"

# 1. Twenty delegates at once. new_id claims ids atomically; the record write
#    must be just as safe, or delegations vanish and their workers are orphaned.
sandbox
N=20
for _ in $(seq 1 $N); do "$WT_SRC" delegate claude "task" >/dev/null 2>&1 & done
wait 2>/dev/null
got=$(jq 'length' .wt/delegations.json 2>/dev/null || echo 0)
ok "all $N concurrent delegations recorded (got $got)" "$(eq "$got" "$N")"
ok "delegations.json still parses"                     "$(jq -e . .wt/delegations.json >/dev/null 2>&1 && echo 1 || echo 0)"
tasks=$(ls .wt/tasks/*.md 2>/dev/null | wc -l | tr -d ' ')
ok "one task file per delegation (got $tasks)"         "$(eq "$tasks" "$N")"

# 2. The record swap must stage its temp file inside .wt/, so the mv is a
#    same-filesystem rename and a concurrent `wt status` can never read a
#    partially written file.
# A bare `mktemp` uses $TMPDIR, which is frequently a different filesystem from
# the repo; every call must name a template under .wt/ instead.
bare=$(grep -c '^$' "$MKTEMP_LOG")
staged=$(grep -c "^$ROOT/repo/\.wt/" "$MKTEMP_LOG")
ok "record temp files staged inside .wt/ ($staged)" "$([ "$staged" -ge "$N" ] && echo 1 || echo 0)"
ok "no temp staged in \$TMPDIR ($bare bare calls)"  "$(eq "$bare" 0)"
leftover=$(ls -A .wt/.deleg.* 2>/dev/null | wc -l | tr -d ' ')
ok "no temp files left behind"            "$(eq "$leftover" 0)"

echo
echo "-- clean never destroys an unread result --"

# 3. A worker that finished and wrote a result, then had its tab closed. The
#    result is the entire deliverable; tidying must not eat it.
sandbox
mkdir -p .wt/tasks .wt/results
cat > .wt/delegations.json <<'J'
{"t1":{"name":"w1","kind":"claude","model":"","pane":"p1","tab":"tab1","worktree":"","worktree_ws":"","dispose":false,"created_by_wt":true}}
J
echo "UNREAD RESULT" > .wt/results/t1.md
: > .wt/tasks/t1.md
HERDR_ALL_GONE=1 "$WT_SRC" clean >/dev/null 2>&1
ok "undelivered result kept"        "$([ -f .wt/results/t1.md ] && echo 1 || echo 0)"
ok "its record kept too"            "$(jq -e 'has("t1")' .wt/delegations.json >/dev/null 2>&1 && echo 1 || echo 0)"
ok "wt result still prints it"      "$(HERDR_ALL_GONE=1 "$WT_SRC" result t1 2>/dev/null | grep -qF 'UNREAD RESULT' && echo 1 || echo 0)"

# 4. Once a wait has handed the result over, cleaning it is what was asked for.
sandbox
mkdir -p .wt/tasks .wt/results
cat > .wt/delegations.json <<'J'
{"t1":{"name":"w1","kind":"claude","model":"","pane":"p1","tab":"tab1","worktree":"","worktree_ws":"","dispose":false,"created_by_wt":true,"delivered":true}}
J
echo "READ RESULT" > .wt/results/t1.md
: > .wt/tasks/t1.md
HERDR_ALL_GONE=1 "$WT_SRC" clean >/dev/null 2>&1
ok "delivered result cleaned"       "$([ -f .wt/results/t1.md ] && echo 0 || echo 1)"
ok "its record cleaned"             "$(jq -e 'has("t1")' .wt/delegations.json >/dev/null 2>&1 && echo 0 || echo 1)"

# 5. A worker still gone with no result at all is ordinary cleanup.
sandbox
mkdir -p .wt/tasks .wt/results
cat > .wt/delegations.json <<'J'
{"t1":{"name":"w1","kind":"claude","model":"","pane":"p1","tab":"tab1","worktree":"","worktree_ws":"","dispose":false,"created_by_wt":true}}
J
: > .wt/tasks/t1.md
HERDR_ALL_GONE=1 "$WT_SRC" clean >/dev/null 2>&1
ok "resultless record cleaned"      "$(jq -e 'has("t1")' .wt/delegations.json >/dev/null 2>&1 && echo 0 || echo 1)"

echo
echo "-- bad invocations fail like a CLI, not like a crashed script --"

sandbox
# 6. Every flag that takes a value must say so, the way --model already does.
for flag in --model --name; do
  err=$("$WT_SRC" delegate claude "task" $flag 2>&1 >/dev/null)
  rc=$?
  ok "$flag with no value: exits non-zero"    "$([ "$rc" != 0 ] && echo 1 || echo 0)"
  ok "$flag with no value: says wt:"          "$(grep -q '^wt: ' <<<"$err" && echo 1 || echo 0)"
  ok "$flag with no value: no bash internals" "$(grep -qi 'unbound variable\|line [0-9]' <<<"$err" && echo 0 || echo 1)"
done

# 7. Missing workspace is a normal environment problem, not a `:?` abort.
sandbox
unset HERDR_WORKSPACE_ID
err=$("$WT_SRC" delegate claude "task" 2>&1 >/dev/null); rc=$?
ok "no workspace: exits non-zero"       "$([ "$rc" != 0 ] && echo 1 || echo 0)"
ok "no workspace: says wt:"             "$(grep -q '^wt: ' <<<"$err" && echo 1 || echo 0)"
ok "no workspace: names the variable"   "$(grep -q 'HERDR_WORKSPACE_ID' <<<"$err" && echo 1 || echo 0)"
ok "no workspace: no bash internals"    "$(grep -qi 'parameter null or not set\|line [0-9]' <<<"$err" && echo 0 || echo 1)"

# 8. Usage asked for is output; usage forced by a bad command is a diagnostic.
#    A caller capturing stdout must not mistake a typo's help text for a result.
sandbox
out=$("$WT_SRC" --help 2>/dev/null); rc=$?
ok "--help: exits zero"                 "$(eq "$rc" 0)"
ok "--help: prints to stdout"           "$(grep -q 'walkietalkie' <<<"$out" && echo 1 || echo 0)"

out=$("$WT_SRC" bogus 2>/dev/null); rc=$?
ok "bad verb: exits non-zero"           "$([ "$rc" != 0 ] && echo 1 || echo 0)"
ok "bad verb: stdout stays empty"       "$([ -z "$out" ] && echo 1 || echo 0)"
err=$("$WT_SRC" bogus 2>&1 >/dev/null)
ok "bad verb: usage goes to stderr"     "$(grep -q 'walkietalkie' <<<"$err" && echo 1 || echo 0)"

out=$("$WT_SRC" 2>/dev/null); rc=$?
ok "no args: exits non-zero"            "$([ "$rc" != 0 ] && echo 1 || echo 0)"
ok "no args: stdout stays empty"        "$([ -z "$out" ] && echo 1 || echo 0)"

echo
echo "-- a failing agent-wait must not take the salvage path down with it --"

# 9. `herdr agent wait` returns non-zero on timeout expiry and for an agent that
#    is already gone — which is exactly when the salvage path matters. As a
#    plain command in the loop body it aborted wt under `set -e`, so the branch
#    written to rescue the transcript could never run.
sandbox
cat > "$BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HERDR_LOG"
case "$1 ${2:-}" in
  "agent list")   echo '{"result":{"agents":[]}}' ;;
  "agent get")    grep -qx "$3" "$HERDR_LIVE" 2>/dev/null || exit 1
                  echo '{"result":{"agent":{"agent_status":"idle"}}}' ;;
  "tab create")   echo '{"result":{"root_pane":{"pane_id":"p1"},"tab":{"tab_id":"tab1"}}}' ;;
  "agent start")  printf '%s\n' "$3" >> "$HERDR_LIVE" ;;
  "agent wait")   exit 1 ;;                      # timed out / agent already gone
  "agent read")   echo 'I refactored the parser and ran the tests.' ;;
  *) ;;
esac
exit 0
STUB
chmod +x "$BIN/herdr"
export HERDR_LOG="$ROOT/repo/herdr.log"; : > "$HERDR_LOG"
"$WT_SRC" delegate claude "task" >/dev/null 2>&1
out=$("$WT_SRC" wait t1 2>"$ROOT/err"); rc=$?
err=$(cat "$ROOT/err")
ok "failing agent wait: still exits non-zero"   "$([ "$rc" != 0 ] && echo 1 || echo 0)"
ok "failing agent wait: salvage file written"   "$([ -f .wt/results/t1.md ] && echo 1 || echo 0)"
ok "failing agent wait: transcript on stdout"   "$(grep -qF 'refactored the parser' <<<"$out" && echo 1 || echo 0)"
ok "failing agent wait: marked SALVAGED"        "$(grep -qF 'SALVAGED TRANSCRIPT' .wt/results/t1.md 2>/dev/null && echo 1 || echo 0)"
ok "failing agent wait: says so on stderr"      "$(grep -qF 'salvaged' <<<"$err" && echo 1 || echo 0)"
ok "failing agent wait: recorded as salvaged"   "$(jq -e '.t1.salvaged == true' .wt/delegations.json >/dev/null 2>&1 && echo 1 || echo 0)"
ok "wt status shows it as salvaged"             "$("$WT_SRC" status 2>/dev/null | grep -q 'salvaged' && echo 1 || echo 0)"

# 10. A caller's --timeout is a budget, not a per-attempt allowance. The re-wait
#     loop used to spend it up to five times over.
: > "$HERDR_LOG"
"$WT_SRC" delegate claude "task" >/dev/null 2>&1
"$WT_SRC" wait t2 --timeout 2000 >/dev/null 2>&1
waits=$(grep -c '^agent wait' "$HERDR_LOG")
ok "timeout honoured once, not 5x (waits=$waits)" "$(eq "$waits" 1)"

echo
echo "-- the bootstrap prompt must be submitted, not just typed --"

# 11. `agent prompt` often types without submitting. Every other call site
#     follows it with Enter; the bootstrap — the one prompt the whole tool
#     depends on — did not, and the scrape that was supposed to catch that
#     matches the text sitting unsent in the input box.
sandbox
export HERDR_LOG="$ROOT/repo/herdr.log"; : > "$HERDR_LOG"
cat > "$BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HERDR_LOG"
case "$1 ${2:-}" in
  "agent list")   echo '{"result":{"agents":[]}}' ;;
  "agent get")    grep -qx "$3" "$HERDR_LIVE" 2>/dev/null || exit 1
                  echo '{"result":{"agent":{"agent_status":"idle"}}}' ;;
  "tab create")   echo '{"result":{"root_pane":{"pane_id":"p1"},"tab":{"tab_id":"tab1"}}}' ;;
  "agent start")  printf '%s\n' "$3" >> "$HERDR_LIVE" ;;
  "agent read")   for i in $(seq 1 60); do printf 't%s.md ' "$i"; done; echo ;;
  *) ;;
esac
exit 0
STUB
chmod +x "$BIN/herdr"
"$WT_SRC" delegate claude "task" >/dev/null 2>&1
ok "bootstrap prompt sent"        "$(grep -q '^agent prompt claude Read \.wt/tasks/t1\.md' "$HERDR_LOG" && echo 1 || echo 0)"
ok "bootstrap Enter pressed"      "$(grep -q '^agent send-keys claude enter' "$HERDR_LOG" && echo 1 || echo 0)"
# The Enter belongs to the bootstrap, so it must come after it in the log.
p=$(grep -n '^agent prompt claude Read' "$HERDR_LOG" | head -1 | cut -d: -f1)
e=$(grep -n '^agent send-keys claude enter' "$HERDR_LOG" | head -1 | cut -d: -f1)
ok "Enter follows the prompt"     "$([ -n "$p" ] && [ -n "$e" ] && [ "$e" -gt "$p" ] && echo 1 || echo 0)"

echo
echo "-- a worktree worker is not a substitute for a plain one --"

# 12. A --worktree worker records dispose:false and the same kind, so it matched
#     the reuse selector. Reusing it sends the task to the main repo while the
#     worker, told to read a path relative to its own cwd, looks inside the
#     worktree — the delegation can never land.
sandbox
export HERDR_LOG="$ROOT/repo/herdr.log"; : > "$HERDR_LOG"
cat > "$BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HERDR_LOG"
case "$1 ${2:-}" in
  # Reports the agents actually started, so unique_name can see a collision the
  # way it would against real herdr — otherwise both workers get called "claude"
  # and the test cannot tell reuse from a fresh start.
  "agent list")      printf '{"result":{"agents":['
                     sep=""
                     while IFS= read -r n; do
                       [ -n "$n" ] || continue
                       printf '%s{"name":"%s"}' "$sep" "$n"; sep=","
                     done < "$HERDR_LIVE"
                     printf ']}}\n' ;;
  "agent get")       grep -qx "$3" "$HERDR_LIVE" 2>/dev/null || exit 1
                     echo '{"result":{"agent":{"agent_status":"idle"}}}' ;;
  "tab create")      echo '{"result":{"root_pane":{"pane_id":"p1"},"tab":{"tab_id":"tab1"}}}' ;;
  "agent start")     printf '%s\n' "$3" >> "$HERDR_LIVE" ;;
  "worktree create") echo "{\"result\":{\"worktree\":{\"path\":\"$WTDIR\",\"workspace_id\":\"ws2\"}}}" ;;
  "agent read")      for i in $(seq 1 60); do printf 't%s.md ' "$i"; done; echo ;;
  *) ;;
esac
exit 0
STUB
chmod +x "$BIN/herdr"
export WTDIR="$ROOT/worktree"; rm -rf "$WTDIR"; mkdir -p "$WTDIR"
"$WT_SRC" delegate claude "worktree task" --worktree >/dev/null 2>&1
"$WT_SRC" delegate claude "plain task" >/dev/null 2>&1
starts=$(grep -c '^agent start' "$HERDR_LOG")
ok "plain delegation started its own worker (starts=$starts)" "$(eq "$starts" 2)"
ok "the two delegations differ in worker"  "$(jq -e '.t1.name != .t2.name' .wt/delegations.json >/dev/null 2>&1 && echo 1 || echo 0)"
ok "worktree delegation kept its worktree" "$(jq -e '.t1.worktree != ""' .wt/delegations.json >/dev/null 2>&1 && echo 1 || echo 0)"
ok "plain delegation has no worktree"      "$(jq -e '.t2.worktree == ""' .wt/delegations.json >/dev/null 2>&1 && echo 1 || echo 0)"
ok "plain task readable where it will look" "$([ -f .wt/tasks/t2.md ] && echo 1 || echo 0)"

# 13. Reuse of an ordinary worker must still happen — the fix must not disable it.
: > "$HERDR_LOG"
"$WT_SRC" delegate claude "another plain task" >/dev/null 2>&1
ok "ordinary reuse still works"  "$(eq "$(grep -c '^agent start' "$HERDR_LOG")" 0)"
ok "reused the plain worker"     "$(jq -e '.t3.name == .t2.name' .wt/delegations.json >/dev/null 2>&1 && echo 1 || echo 0)"

echo
printf 'TOTAL passed=%d failed=%d\n' "$pass" "$fail"
[ "$fail" = 0 ]
