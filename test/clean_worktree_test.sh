#!/usr/bin/env bash
# Verifies `wt clean` never leaves herdr's workspace behind on a worktree that
# is gone, whoever removed it, and that a worktree it can't remove keeps its
# record so a later clean can finish the job.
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
yes_if() { "$@" >/dev/null 2>&1 && echo 1 || echo 0; }

# --- stub herdr -------------------------------------------------------------
# Every worker is gone. `worktree remove` refuses (HERDR_REMOVE=fail) or
# removes $HERDR_WT_PATH and closes the workspace, as herdr does; `workspace
# get` finds a workspace until something closed it. Calls go to $HERDR_LOG.
BIN="$ROOT/bin"; mkdir -p "$BIN"
cat > "$BIN/herdr" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$HERDR_LOG"
case "$1 ${2:-}" in
  "agent get") exit 1 ;;
  "worktree remove")
    if [ "${HERDR_REMOVE:-ok}" = fail ]; then
      echo "error: stub-refused: dirty worktree" >&2; exit 1
    fi
    git worktree remove --force "$HERDR_WT_PATH" && echo "$4" >> "$HERDR_CLOSED" ;;
  "workspace get")   ! grep -qx "$3" "$HERDR_CLOSED" ;;
  "workspace close") echo "$3" >> "$HERDR_CLOSED" ;;
  *) ;;
esac
STUB
chmod +x "$BIN/herdr"

# --- sandbox ----------------------------------------------------------------
# A repo with one worker worktree at $WTP, recorded as delegation t1 on
# herdr workspace ws7, its result already read.
sandbox() {
  rm -rf "$ROOT/repo" "$ROOT/home" "$ROOT/wt1"
  mkdir -p "$ROOT/repo" "$ROOT/home/.config"
  git -C "$ROOT/repo" init -q -b main
  git -C "$ROOT/repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  WTP="$ROOT/wt1"
  git -C "$ROOT/repo" worktree add -q -b worker "$WTP"
  export HOME="$ROOT/home" XDG_CONFIG_HOME="$ROOT/home/.config"
  export HERDR_ENV=1 HERDR_WORKSPACE_ID=ws1 HERDR_PANE_ID=p0
  export PATH="$BIN:/usr/bin:/bin"
  export HERDR_LOG="$ROOT/herdr.log" HERDR_CLOSED="$ROOT/closed" HERDR_WT_PATH="$WTP"
  unset HERDR_REMOVE
  : > "$HERDR_LOG"; : > "$HERDR_CLOSED"
  cd "$ROOT/repo"
  mkdir -p .wt/tasks .wt/results
  jq -n --arg wtp "$WTP" '{t1:{name:"w1",kind:"claude",model:"",pane:"p1",tab:"tab1",worktree:$wtp,worktree_ws:"ws7",dispose:false,created_by_wt:true,delivered:true}}' > .wt/delegations.json
  : > .wt/tasks/t1.md
}
record_kept() { jq -e 'has("t1")' .wt/delegations.json >/dev/null 2>&1 && echo 1 || echo 0; }
ws_closed() { grep -qx ws7 "$HERDR_CLOSED" && echo 1 || echo 0; }

echo "-- a worktree herdr removes takes its workspace with it --"

# 1. The ordinary case: herdr's own remove does both.
sandbox
"$WT_SRC" clean >/dev/null 2>&1
ok "worktree removed"                 "$([ -d "$WTP" ] && echo 0 || echo 1)"
ok "workspace closed"                 "$(ws_closed)"
ok "record cleaned"                   "$([ "$(record_kept)" = 0 ] && echo 1 || echo 0)"

echo
echo "-- a worktree removed behind herdr's back still loses its workspace --"

# 2. The agent ran `git worktree remove --force` itself: nothing on disk, but
#    herdr's workspace on it stays open until someone closes it.
sandbox
git worktree remove --force "$WTP"
"$WT_SRC" clean >/dev/null 2>&1
ok "workspace closed"                 "$(ws_closed)"
ok "record cleaned"                   "$([ "$(record_kept)" = 0 ] && echo 1 || echo 0)"

# 3. herdr refuses but git's own remove works: the git fallback must close
#    herdr's workspace too.
sandbox
export HERDR_REMOVE=fail
"$WT_SRC" clean >/dev/null 2>&1
ok "worktree removed by git"          "$([ -d "$WTP" ] && echo 0 || echo 1)"
ok "workspace closed"                 "$(ws_closed)"

echo
echo "-- a dirty worktree stays, and so does what finds it again --"

# 4. Uncommitted work blocks both removes. The worktree stays, herdr's reason
#    is shown rather than swallowed, and the record stays: it's the only
#    thing that knows herdr's workspace once the worktree goes.
sandbox
export HERDR_REMOVE=fail
echo wip > "$WTP/scratch.txt"
out=$("$WT_SRC" clean 2>&1)
ok "worktree left in place"           "$([ -d "$WTP" ] && echo 1 || echo 0)"
ok "workspace left open"              "$([ "$(ws_closed)" = 0 ] && echo 1 || echo 0)"
ok "record kept"                      "$(record_kept)"
ok "herdr's reason shown"             "$(yes_if grep -qF 'stub-refused: dirty worktree' <<<"$out")"
ok "says how to force it through herdr" "$(yes_if grep -qF 'herdr worktree remove --workspace ws7 --force' <<<"$out")"

# 5. The agent then force-removes it with git, as they do; the next clean
#    closes herdr's workspace and drops the record.
git worktree remove --force "$WTP"
"$WT_SRC" clean >/dev/null 2>&1
ok "workspace closed on the next clean" "$(ws_closed)"
ok "record cleaned"                   "$([ "$(record_kept)" = 0 ] && echo 1 || echo 0)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
