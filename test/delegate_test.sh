#!/usr/bin/env bash
# Verifies `wt delegate`: what reaches `herdr agent start`, how `--model` merges
# with a tier's own model, how it affects worker reuse, and what the worker is
# told to do when it finishes.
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
has()   { grep -qF -- "$2" "$1" && echo 1 || echo 0; }
hasnt() { grep -qF -- "$2" "$1" && echo 0 || echo 1; }

# --- stub herdr -------------------------------------------------------------
BIN="$ROOT/bin"; mkdir -p "$BIN"
cat > "$BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HERDR_LOG"
case "$1 ${2:-}" in
  "agent list")   echo '{"result":{"agents":[]}}' ;;
  "agent get")    grep -qx "$3" "$HERDR_LIVE" 2>/dev/null || exit 1
                  echo '{"result":{"agent":{"agent_status":"idle"}}}' ;;
  "tab create")   echo '{"result":{"root_pane":{"pane_id":"p1"},"tab":{"tab_id":"tab1"}}}' ;;
  "agent start")  printf '%s\n' "$3" >> "$HERDR_LIVE" ;;
  "agent prompt") ;;
  "agent wait")   ;;
  # HERDR_READ fakes a worker's terminal for salvage tests. The default keeps
  # delegate's "did the prompt land?" grep satisfied, so it stays fast.
  "agent read")   if [ -n "${HERDR_READ:-}" ]; then printf '%s\n' "$HERDR_READ"
                  else echo 't1.md t2.md t3.md t4.md t5.md t6.md'; fi ;;
  *) ;;
esac
exit 0
STUB
chmod +x "$BIN/herdr"

# --- sandbox ----------------------------------------------------------------
# Fresh repo + empty XDG config so the real ~/.config/wt/config can't leak in.
sandbox() {
  rm -rf "$ROOT/repo" "$ROOT/home"
  mkdir -p "$ROOT/repo" "$ROOT/home/.config"
  git -C "$ROOT/repo" init -q
  export HOME="$ROOT/home" XDG_CONFIG_HOME="$ROOT/home/.config"
  export HERDR_ENV=1 HERDR_WORKSPACE_ID=ws1 HERDR_PANE_ID=p0
  export WT_SUBMIT_DELAY=0
  export PATH="$BIN:/usr/bin:/bin"
  unset HERDR_PLUGIN_ROOT WT_BIN_DIR WT_LINK HERDR_BIN_PATH HERDR_READ
  export HERDR_LOG="$ROOT/repo/herdr.log" HERDR_LIVE="$ROOT/repo/live"
  : > "$HERDR_LOG"; : > "$HERDR_LIVE"
  cd "$ROOT/repo"
}
starts() { grep '^agent start' "$HERDR_LOG"; }          # every agent start
last_start() { starts | tail -1 > "$ROOT/last"; echo "$ROOT/last"; }
# Bootstrap prompts wt sends to workers. A ping instruction shows up here as the
# literal text `herdr agent prompt ...` inside one, distinct from the log's own
# `agent prompt` lines.
prompts() { grep '^agent prompt' "$HERDR_LOG" > "$ROOT/prompts"; echo "$ROOT/prompts"; }

# 1. bare kind + --model
sandbox
"$WT_SRC" delegate claude "task" --model opus >/dev/null
l=$(last_start)
ok "bare kind: model passed after --" "$(has "$l" '-- --model opus')"
ok "bare kind: kind untouched"        "$(has "$l" '--kind claude')"

# 2. tier with no model of its own
sandbox
printf 'coding = opencode --foo bar\n' > .wt.conf
"$WT_SRC" delegate coding "task" --model kimi-k2 >/dev/null
l=$(last_start)
ok "tier args preserved"        "$(has "$l" '-- --foo bar')"
ok "tier + model appended"      "$(has "$l" '--foo bar --model kimi-k2')"

# 3. tier that sets a model — explicit --model must REPLACE it
sandbox
printf 'reasoning = claude --model sonnet --verbose\n' > .wt.conf
"$WT_SRC" delegate reasoning "task" --model opus >/dev/null
l=$(last_start)
ok "tier model replaced"        "$(has "$l" '--model opus')"
ok "tier model gone"            "$(hasnt "$l" '--model sonnet')"
ok "one --model only"           "$([ "$(grep -o -- '--model' "$l" | wc -l)" = 1 ] && echo 1 || echo 0)"
ok "other tier args kept"       "$(has "$l" '--verbose')"

# 4. tier using the --model=X form
sandbox
printf 'reasoning = claude --model=sonnet --verbose\n' > .wt.conf
"$WT_SRC" delegate reasoning "task" --model opus >/dev/null
l=$(last_start)
ok "--model=X form replaced"    "$(hasnt "$l" '--model=sonnet')"
ok "--model=X form: new model"  "$(has "$l" '--model opus')"

# 5. no --model: unchanged behaviour
sandbox
printf 'coding = opencode --foo bar\n' > .wt.conf
"$WT_SRC" delegate coding "task" >/dev/null
l=$(last_start)
ok "no --model: none injected"  "$(hasnt "$l" '--model')"
ok "no --model: tier args kept" "$(has "$l" '-- --foo bar')"

# 6. reuse: same tier + same model reuses the worker
sandbox
"$WT_SRC" delegate claude "one" --model opus >/dev/null
"$WT_SRC" delegate claude "two" --model opus >/dev/null
ok "same model reuses worker"   "$([ "$(starts | wc -l)" = 1 ] && echo 1 || echo 0)"

# 7. no reuse across models
sandbox
"$WT_SRC" delegate claude "one" --model opus >/dev/null
"$WT_SRC" delegate claude "two" --model sonnet >/dev/null
ok "different model: new worker" "$([ "$(starts | wc -l)" = 2 ] && echo 1 || echo 0)"
ok "second worker got sonnet"    "$(has "$(last_start)" '--model sonnet')"

# 8. a modelless request must not adopt a model-bearing worker
sandbox
"$WT_SRC" delegate claude "one" --model opus >/dev/null
"$WT_SRC" delegate claude "two" >/dev/null
ok "modelless: does not reuse"   "$([ "$(starts | wc -l)" = 2 ] && echo 1 || echo 0)"

# 9. the model is recorded on the delegation
sandbox
id=$("$WT_SRC" delegate claude "task" --model opus)
ok "model stored in record" \
   "$([ "$(jq -r --arg i "$id" '.[$i].model' .wt/delegations.json)" = opus ] && echo 1 || echo 0)"

# 10. --name onto a live worker: model can't be changed, so warn and keep truth
sandbox
"$WT_SRC" delegate claude "one" --model opus >/dev/null
err=$("$WT_SRC" delegate claude "two" --name claude --model sonnet 2>&1 >/dev/null)
id2=$(jq -r 'to_entries|last|.key' .wt/delegations.json)
ok "reuse warns model ignored"  "$(grep -q 'ignored' <<<"$err" && echo 1 || echo 0)"
ok "reuse records live model"   "$([ "$(jq -r --arg i "$id2" '.[$i].model' .wt/delegations.json)" = opus ] && echo 1 || echo 0)"
ok "reuse started no 2nd agent" "$([ "$(starts | wc -l)" = 1 ] && echo 1 || echo 0)"

# 11. argument validation
sandbox
err=$("$WT_SRC" delegate claude "task" --model 2>&1 >/dev/null); rc=$?
ok "--model with no value fails" "$([ "$rc" != 0 ] && grep -q 'needs a value' <<<"$err" && echo 1 || echo 0)"
err=$("$WT_SRC" delegate claude "task" --bogus 2>&1 >/dev/null); rc=$?
ok "unknown option still fails"  "$([ "$rc" != 0 ] && grep -q 'unknown option' <<<"$err" && echo 1 || echo 0)"

# 12. completion ping: the worker is told to poke the pane that delegated
sandbox
echo p0 >> "$HERDR_LIVE"          # the delegating pane is itself an agent
id=$("$WT_SRC" delegate claude "task")
l=$(prompts)
ok "ping: targets the delegating pane" "$(has "$l" 'herdr agent prompt p0')"
ok "ping: names the delegation"        "$(has "$l" "wt: $id finished")"
ok "ping: routes via wt result"        "$(has "$l" "run: wt result $id")"
ok "ping: result file still required"  "$(has "$l" ".wt/results/$id.md")"
# `agent prompt` often types without submitting, so the ping must press Enter.
ok "ping: presses enter after"         "$(has "$l" 'herdr agent send-keys p0 enter')"
ok "ping: settles before enter"        "$(has "$l" 'sleep 1 && herdr agent send-keys')"

# 13. a delegating pane that is no agent gets no ping — `agent prompt` is for
# agents, and a human at a shell must not have this typed at them.
sandbox
id=$("$WT_SRC" delegate claude "task")
l=$(prompts)
ok "no ping when pane is not an agent" "$(hasnt "$l" 'herdr agent prompt')"
ok "bootstrap intact without a ping"   "$(has "$l" "Read .wt/tasks/$id.md")"

# 14. a worker that wrote a result is untouched by any of the salvage path
sandbox
id=$("$WT_SRC" delegate claude "task")
echo 'the real result' > ".wt/results/$id.md"
out=$("$WT_SRC" wait "$id" 2>/dev/null); rc=$?
ok "wait: prints the result"    "$([ "$rc" = 0 ] && grep -q 'the real result' <<<"$out" && echo 1 || echo 0)"
ok "wait: not marked salvaged"  "$([ "$(jq -r --arg i "$id" '.[$i].salvaged // false' .wt/delegations.json)" = false ] && echo 1 || echo 0)"

# 15. settled with no result — scrape the terminal before the tab takes it away
sandbox
id=$("$WT_SRC" delegate claude "task" --dispose)
export HERDR_READ='I fixed the parser but forgot to write the file'
err=$("$WT_SRC" wait "$id" 2>&1 >/dev/null); rc=$?
ok "salvage: exits non-zero"        "$([ "$rc" != 0 ] && echo 1 || echo 0)"
ok "salvage: warns on stderr"       "$(grep -q 'salvaged its transcript' <<<"$err" && echo 1 || echo 0)"
ok "salvage: transcript captured"   "$(grep -q 'forgot to write the file' ".wt/results/$id.md" && echo 1 || echo 0)"
ok "salvage: file marked as such"   "$(grep -q 'SALVAGED TRANSCRIPT' ".wt/results/$id.md" && echo 1 || echo 0)"
ok "salvage: record flagged"        "$([ "$(jq -r --arg i "$id" '.[$i].salvaged' .wt/delegations.json)" = true ] && echo 1 || echo 0)"
ok "salvage: status says salvaged"  "$("$WT_SRC" status 2>/dev/null | grep -q salvaged && echo 1 || echo 0)"
ok "salvage: --dispose tab kept"    "$(hasnt "$HERDR_LOG" 'tab close')"
ok "salvage: wt result warns"       "$("$WT_SRC" result "$id" 2>&1 >/dev/null | grep -q 'not a result the worker wrote' && echo 1 || echo 0)"
unset HERDR_READ

# 16. nothing to salvage — fail as before rather than leave an empty result
sandbox
id=$("$WT_SRC" delegate claude "task")
export HERDR_READ='   '
err=$("$WT_SRC" wait "$id" 2>&1 >/dev/null); rc=$?
ok "empty transcript: still fails"    "$([ "$rc" != 0 ] && grep -q 'no result at' <<<"$err" && echo 1 || echo 0)"
ok "empty transcript: no result file" "$(test ! -f ".wt/results/$id.md" && echo 1 || echo 0)"
unset HERDR_READ

# 17. --any returns whichever delegation has landed, not the first delegated
sandbox
a=$("$WT_SRC" delegate claude "one" --name w-a)
b=$("$WT_SRC" delegate claude "two" --name w-b)
echo 'second worker done' > ".wt/results/$b.md"
out=$("$WT_SRC" wait --any 2>"$ROOT/err"); rc=$?
ok "--any: exits 0"              "$([ "$rc" = 0 ] && echo 1 || echo 0)"
ok "--any: prints that result"   "$(grep -q 'second worker done' <<<"$out" && echo 1 || echo 0)"
ok "--any: names the id"         "$(grep -q "$b landed" "$ROOT/err" && echo 1 || echo 0)"
ok "--any: marks it delivered"   "$([ "$(jq -r --arg i "$b" '.[$i].delivered' .wt/delegations.json)" = true ] && echo 1 || echo 0)"
ok "--any: leaves the other"     "$([ "$(jq -r --arg i "$a" '.[$i].delivered // false' .wt/delegations.json)" = false ] && echo 1 || echo 0)"

# 18. a result that landed while the previous one was being handled is not
# skipped: outstanding means undelivered, not resultless.
echo 'first worker done' > ".wt/results/$a.md"
out=$("$WT_SRC" wait --any 2>/dev/null); rc=$?
ok "--any: picks up the backlog" "$([ "$rc" = 0 ] && grep -q 'first worker done' <<<"$out" && echo 1 || echo 0)"
err=$("$WT_SRC" wait --any 2>&1 >/dev/null); rc=$?
ok "--any: then reports drained" "$([ "$rc" != 0 ] && grep -q 'nothing outstanding' <<<"$err" && echo 1 || echo 0)"

# 19. --any gives up rather than hang once no worker is working, and says what
# each one is actually doing (the stub reports idle).
sandbox
id=$("$WT_SRC" delegate claude "task")
err=$("$WT_SRC" wait --any 2>&1 >/dev/null); rc=$?
ok "--any: stops when idle"      "$([ "$rc" != 0 ] && grep -q 'no worker is working' <<<"$err" && echo 1 || echo 0)"
ok "--any: reports worker state" "$(grep -qE "$id +claude +idle" <<<"$err" && echo 1 || echo 0)"
ok "--any: points at salvage"    "$(grep -q 'wt wait <id> salvages' <<<"$err" && echo 1 || echo 0)"

# 20. --any timeout and argument validation
sandbox
id=$("$WT_SRC" delegate claude "task")
err=$("$WT_SRC" wait --any --timeout 1000 2>&1 >/dev/null); rc=$?
ok "--any: honours --timeout"    "$([ "$rc" != 0 ] && grep -q 'timed out' <<<"$err" && echo 1 || echo 0)"
err=$("$WT_SRC" wait --any --timeout abc 2>&1 >/dev/null); rc=$?
ok "--any: rejects bad timeout"  "$([ "$rc" != 0 ] && grep -q 'usage' <<<"$err" && echo 1 || echo 0)"
err=$("$WT_SRC" wait --any bogus 2>&1 >/dev/null); rc=$?
ok "--any: rejects stray args"   "$([ "$rc" != 0 ] && grep -q 'usage' <<<"$err" && echo 1 || echo 0)"

# 21. wt answer submits too — an answer left in a blocked worker's input box
# keeps it blocked forever, which is the same stall as the ping.
sandbox
"$WT_SRC" delegate claude "task" >/dev/null
"$WT_SRC" answer claude "yes, use sqlite" >/dev/null
ok "answer: sends the text"   "$(has "$HERDR_LOG" 'agent prompt claude yes, use sqlite')"
ok "answer: presses enter"    "$(has "$HERDR_LOG" 'agent send-keys claude enter')"

printf '\nTOTAL passed=%d failed=%d\n' "$pass" "$fail"
[ "$fail" = 0 ]
