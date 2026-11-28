#!/usr/bin/env bash
# Verifies how `wt delegate` launches OpenCode: 2.x workers run the full TUI
# --standalone on a session wt makes first (`opencode api --standalone
# session.create`), with --model/--agent moved into that session; 1.x keeps
# --model on the launch line. Stubs herdr and opencode — nothing real runs.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WT_SRC="${WT_SRC:-$(dirname "$HERE")/wt}"
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
pass=0; fail=0

ok() { if [ "$2" = 1 ]; then pass=$((pass+1)); printf '  ok   %s\n' "$1"
  else fail=$((fail+1)); printf '  FAIL %s\n' "$1"; fi; }
has()   { grep -qF -- "$2" "$1" && echo 1 || echo 0; }
hasnt() { grep -qF -- "$2" "$1" && echo 0 || echo 1; }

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
  "worktree create") echo "{\"result\":{\"path\":\"$PWD/wtree\",\"workspace_id\":\"w9\"}}" ;;
  "agent read")   printf '%s\n' "${HERDR_READ:-t1.md t2.md t3.md t4.md t5.md t6.md}" ;;
esac
exit 0
STUB
# OC_VERSION picks the major; OC_FAIL makes session.create refuse.
cat > "$BIN/opencode" <<'STUB'
#!/usr/bin/env bash
printf '%s|cwd=%s\n' "$*" "$PWD" >> "$OC_LOG"
case "$1" in
  --version) echo "opencode v${OC_VERSION:-2.4.2}"; exit 0;;
  api) while [ $# -gt 0 ]; do [ "$1" = -d ] && printf '%s\n' "$2" >> "$OC_BODY"; shift; done
       if [ -n "${OC_FAILERR:-}" ]; then printf 'boom\nHTTP 500 Server Error\n' >&2; exit 1; fi
       if [ -n "${OC_FAIL:-}" ]; then echo '{"_tag":"InvalidRequestError","message":"Expected Model.Ref | null"}'; exit 1; fi
       echo '{"data":{"id":"ses_w1"}}'; exit 0;;
esac
exit 0
STUB
chmod +x "$BIN/herdr" "$BIN/opencode"

READY=$'ctrl+p commands\n┃  Build · Lamp Two Fake Lamps · high\n╹▀▀▀ t1.md'
sandbox() {
  rm -rf "$ROOT/repo" "$ROOT/home"
  mkdir -p "$ROOT/repo" "$ROOT/home/.config"
  git -C "$ROOT/repo" init -q
  export HOME="$ROOT/home" XDG_CONFIG_HOME="$ROOT/home/.config"
  export HERDR_ENV=1 HERDR_WORKSPACE_ID=ws1 HERDR_PANE_ID=p0 WT_SUBMIT_DELAY=0
  export PATH="$BIN:/usr/bin:/bin"
  unset HERDR_PLUGIN_ROOT WT_BIN_DIR WT_LINK HERDR_BIN_PATH OC_FAIL OC_FAILERR
  export OC_VERSION=2.4.2 WT_READY_TIMEOUT=2
  export HERDR_READ="$READY"
  export HERDR_LOG="$ROOT/repo/herdr.log" HERDR_LIVE="$ROOT/repo/live"
  export OC_LOG="$ROOT/oc.log" OC_BODY="$ROOT/oc.body"
  : > "$HERDR_LOG"; : > "$HERDR_LIVE"; : > "$OC_LOG"; : > "$OC_BODY"
  cd "$ROOT/repo"
}
last_start() { grep '^agent start' "$HERDR_LOG" | tail -1 > "$ROOT/last"; echo "$ROOT/last"; }
jqb() { jq -r "$1" "$OC_BODY" 2>/dev/null | head -1; }

# 1. bare opencode on v2
sandbox
"$WT_SRC" delegate opencode "t" >/dev/null
l=$(last_start)
ok "v2: standalone on the session"   "$(has "$l" '-- --standalone -s ses_w1')"
ok "v2: no mini"                     "$(hasnt "$l" mini)"
ok "v2: session.create called standalone" "$(has "$OC_LOG" 'api --standalone session.create')"
ok "v2: session.create run from /tmp" "$(has "$OC_LOG" 'cwd=/tmp')"
ok "v2: location is the worker's folder" "$([ "$(jqb .location.directory)" = "$(pwd -P)" ] || [ "$(jqb .location.directory)" = "$PWD" ] && echo 1 || echo 0)"

# 2. --model with variant
sandbox
"$WT_SRC" delegate opencode "t" --model fake/m#high >/dev/null
l=$(last_start)
ok "model: providerID"  "$([ "$(jqb .model.providerID)" = fake ] && echo 1 || echo 0)"
ok "model: id"          "$([ "$(jqb .model.id)" = m ] && echo 1 || echo 0)"
ok "model: variant"     "$([ "$(jqb .model.variant)" = high ] && echo 1 || echo 0)"
ok "model: not on the launch line" "$(hasnt "$l" --model)"
ok "model: standalone"  "$(has "$l" '--standalone -s ses_w1')"

# 3. tier with a model (and -m, and --agent)
sandbox
printf 'coding = opencode --model fake/m --agent plan --foo bar\n' > .wt.conf
"$WT_SRC" delegate coding "t" >/dev/null
l=$(last_start)
ok "tier: providerID"   "$([ "$(jqb .model.providerID)" = fake ] && echo 1 || echo 0)"
ok "tier: no variant"   "$([ "$(jqb '.model.variant // "none"')" = none ] && echo 1 || echo 0)"
ok "tier: agent in body" "$([ "$(jqb .agent)" = plan ] && echo 1 || echo 0)"
ok "tier: other args pass through" "$(has "$l" '--foo bar')"
ok "tier: --agent off the launch line" "$(hasnt "$l" --agent)"
sandbox
printf 'coding = opencode -m fake/old#low\n' > .wt.conf
"$WT_SRC" delegate coding "t" --model fake/new >/dev/null
ok "explicit --model beats a tier's -m" "$([ "$(jqb .model.id)" = new ] && echo 1 || echo 0)"
ok "tier -m gone from launch" "$(hasnt "$(last_start)" ' -m ')"

# 4. typed session: alone skips session.create; with a model is refused
sandbox
printf 'coding = opencode -s ses_mine\n' > .wt.conf
"$WT_SRC" delegate coding "t" >/dev/null
l=$(last_start)
ok "typed -s: no session.create" "$(hasnt "$OC_LOG" session.create)"
ok "typed -s: kept, standalone"  "$(has "$l" '--standalone -s ses_mine')"
sandbox
printf 'coding = opencode -c\n' > .wt.conf
out=$("$WT_SRC" delegate coding "t" --model fake/m 2>&1); rc=$?
ok "typed -c + model: refused"   "$([ "$rc" != 0 ] && echo 1 || echo 0)"
ok "refusal says why"            "$(grep -qi 'session' <<<"$out" && echo 1 || echo 0)"
ok "refusal starts nothing"      "$(hasnt "$HERDR_LOG" 'agent start')"

# 5. session.create fails: opencode's message, nothing started
sandbox
out=$(OC_FAIL=1 "$WT_SRC" delegate opencode "t" --model fake/bad 2>&1); rc=$?
ok "failure: non-zero"           "$([ "$rc" != 0 ] && echo 1 || echo 0)"
ok "failure: opencode's message" "$(grep -qF 'Expected Model.Ref' <<<"$out" && echo 1 || echo 0)"
ok "failure: nothing started"    "$(hasnt "$HERDR_LOG" 'agent start')"

# 6. no v2 launch lacks --standalone
sandbox
printf 'a = opencode\nb = opencode --foo\nc = opencode -s ses_x\n' > .wt.conf
for t in opencode a b c; do "$WT_SRC" delegate $t "t" --dispose >/dev/null 2>&1; done
n=$(grep -c '^agent start' "$HERDR_LOG"); m=$(grep '^agent start' "$HERDR_LOG" | grep -c -- '--standalone')
ok "every v2 launch is standalone ($m of $n)" "$([ "$n" = 4 ] && [ "$m" = 4 ] && echo 1 || echo 0)"

# 7. readiness: the prompt box itself, never prompting into a model that can't be used
notready() { # label screen
  sandbox
  export HERDR_READ="$2"
  out=$("$WT_SRC" delegate opencode "t" 2>&1); rc=$?
  ok "$1: dies"              "$([ "$rc" != 0 ] && echo 1 || echo 0)"
  ok "$1: nothing prompted"  "$(hasnt "$HERDR_LOG" '^agent prompt' >/dev/null; grep -q '^agent prompt' "$HERDR_LOG" && echo 0 || echo 1)"
  ok "$1: record kept for clean" "$([ "$(jq 'length' .wt/delegations.json 2>/dev/null)" = 1 ] && echo 1 || echo 0)"
}
notready "unavailable box" $'ctrl+p commands\n┃  Build · nope (unavailable) Fake Lamps\n╹▀▀▀ t1.md'
ok "unavailable: message names the model" "$(grep -qF "can't use this session's model (" <<<"$out" && grep -qF 'wt clean' <<<"$out" && echo 1 || echo 0)"
notready "wrapped unavailable box" $'ctrl+p commands\n┃  Build · lamp-1\n┃  (unavailable) fake\n╹▀▀▀ t1.md'
notready "reply footer above an empty box" $'┃ Build · Lamp One\nsome reply\nctrl+p commands\n┃\n╹▀▀▀ t1.md'
ok "empty box: plain message" "$(grep -qF 'never became ready' <<<"$out" && echo 1 || echo 0)"
notready "no footer" $'┃  Build · Lamp One Fake Lamps\n╹▀▀▀ t1.md'
sandbox
"$WT_SRC" delegate opencode "t" >/dev/null 2>"$ROOT/err"
ok "ready screen: prompts, no complaint" "$([ ! -s "$ROOT/err" ] && grep -q '^agent prompt' "$HERDR_LOG" && echo 1 || echo 0)"
sandbox
export HERDR_READ=$'┃ old reply\nctrl+p commands\n┃  Build · Lamp One Fake Lamps\n┃  second line\n╹▀▀▀ t1.md'
"$WT_SRC" delegate opencode "t" >/dev/null 2>"$ROOT/err"
ok "multi-line box with a model line is ready" "$([ ! -s "$ROOT/err" ] && echo 1 || echo 0)"

# 7b. model must be provider/model on v2
for m in kimi-k2 /m fake/ '#high'; do
  sandbox
  out=$("$WT_SRC" delegate opencode "t" --model "$m" 2>&1); rc=$?
  ok "bad model '$m': refused" "$([ "$rc" != 0 ] && grep -qF "isn't an opencode model (provider/model)" <<<"$out" && echo 1 || echo 0)"
  ok "bad model '$m': no create, no start" "$([ "$(hasnt "$OC_LOG" session.create)$(hasnt "$HERDR_LOG" "agent start")" = 11 ] && echo 1 || echo 0)"
done
sandbox
printf 'coding = opencode --model kimi-k2\n' > .wt.conf
out=$("$WT_SRC" delegate coding "t" 2>&1); rc=$?
ok "bare tier model refused on v2" "$([ "$rc" != 0 ] && echo 1 || echo 0)"

# 7c. session.create failure details
sandbox
out=$(OC_FAILERR=1 "$WT_SRC" delegate opencode "t" 2>&1); rc=$?
ok "empty stdout: stderr's last line" "$(grep -qF 'create failed: HTTP 500 Server Error' <<<"$out" && [[ "$out" != *' ' ]] && echo 1 || echo 0)"
sandbox
out=$(OC_FAIL=1 "$WT_SRC" delegate opencode "t" --model a/b --worktree 2>&1); rc=$?
ok "worktree left: says where" "$(grep -qF "worktree left at $PWD/wtree" <<<"$out" && echo 1 || echo 0)"

# 8. 1.x unchanged
sandbox
export OC_VERSION=1.14.0
"$WT_SRC" delegate opencode "t" --model fake/m >/dev/null
l=$(last_start)
ok "1.x: --model on the launch line" "$(has "$l" '-- --model fake/m')"
ok "1.x: no session.create"     "$(hasnt "$OC_LOG" session.create)"
ok "1.x: no --standalone"       "$(hasnt "$l" --standalone)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
