#!/usr/bin/env bash
# Covers `wt install` / `wt uninstall`: where wt lands on PATH, that a
# plugin-store install survives Herdr relocating its build checkout, and that
# nothing already on the machine gets clobbered.
#
# SAFETY: wt's installer prunes wt copies from every directory it considers a
# candidate. If this suite's sandbox ever leaks, it deletes the wt of whoever
# ran it. Isolation is therefore enforced, not assumed: sandbox() pins HOME,
# PATH and WT_BIN_PROBE inside $SB, and the suite refuses to start — and
# re-checks at the end — that the caller's own wt is untouched.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WT_SRC="${WT_SRC:-$(dirname "$HERE")/wt}"
[ -x "$WT_SRC" ] || { echo "no wt at $WT_SRC" >&2; exit 2; }

ORIG_PATH="$PATH"
REAL_WT=$(command -v wt 2>/dev/null || true)
REAL_WT_TARGET=""
[ -n "$REAL_WT" ] && REAL_WT_TARGET=$(readlink "$REAL_WT" 2>/dev/null || echo copy)

SB=$(mktemp -d)
trap 'rm -rf "$SB"' EXIT
pass=0; fail=0
ok() {
  if [ "$2" = 1 ]; then pass=$((pass+1)); printf '  ok   %s\n' "$1"
  else fail=$((fail+1)); printf '  FAIL %s\n' "$1"; fi
}
yes_no() { if "$@" >/dev/null 2>&1; then echo 1; else echo 0; fi; }

# A fake herdr, so co-location has something to co-locate with.
fake_herdr() { mkdir -p "$1"; printf '#!/bin/sh\nexit 0\n' > "$1/herdr"; chmod +x "$1/herdr"; }

sandbox() {
  rm -rf "$SB/home" "$SB/stub" "$SB/staging" "$SB/opt"
  mkdir -p "$SB/home/.local/bin" "$SB/stub"
  export HOME="$SB/home" XDG_CONFIG_HOME="$SB/home/.config"
  # Nothing outside $SB may be reachable: PATH feeds `command -v herdr` and
  # WT_BIN_PROBE feeds the probe list, and both become prune targets.
  export PATH="$SB/stub:/usr/bin:/bin"
  export WT_BIN_PROBE="$SB/home/.local/bin"
  unset HERDR_BIN_PATH WT_BIN_DIR WT_LINK HERDR_PLUGIN_ROOT
}
LBIN() { echo "$HOME/.local/bin/wt"; }

# --- 1. plugin-store install: build runs in a staging checkout herdr moves ---
sandbox
mkdir -p "$SB/staging"; cp "$WT_SRC" "$SB/staging/wt"; chmod +x "$SB/staging/wt"
( cd "$SB/staging" && ./wt install ) >/dev/null 2>&1
rm -rf "$SB/staging"                       # herdr relocates the checkout
ok "store install: wt exists after relocation" "$(yes_no test -x "$(LBIN)")"
ok "store install: a copy, not a link"         "$(yes_no test ! -L "$(LBIN)")"
ok "store install: still runs"                 "$(yes_no "$(LBIN)" --help)"

# --- 2. re-install over an existing install ---
"$WT_SRC" install >/dev/null 2>&1
ok "reinstall: still present" "$(yes_no test -x "$(LBIN)")"
ok "reinstall: still runs"    "$(yes_no "$(LBIN)" --help)"

# --- 3. a foreign wt must never be overwritten ---
sandbox
printf '#!/bin/sh\necho not-ours\n' > "$(LBIN)"; chmod +x "$(LBIN)"
out=$("$WT_SRC" install 2>&1)
ok "foreign wt: left alone"    "$(yes_no grep -q not-ours "$(LBIN)")"
ok "foreign wt: warns"         "$(yes_no grep -q 'not wt' <<<"$out")"
ok "foreign wt: install still succeeds" "$(yes_no grep -q 'claude: installed' <<<"$out")"

# --- 4. a dangling symlink from an older install must be repaired ---
# -e is false for a dangling link; only -L sees it, and `ln -s` without -f
# fails "File exists" — the 0.3.0 bug that aborted the whole install.
sandbox
ln -s "$SB/gone/wt" "$(LBIN)"
out=$("$WT_SRC" install 2>&1)
ok "dangling link: repaired"      "$(yes_no test -x "$(LBIN)")"
ok "dangling link: runs"          "$(yes_no "$(LBIN)" --help)"
ok "dangling link: integrations still installed" "$(yes_no grep -q 'agy: installed' <<<"$out")"

# --- 5. HERDR_PLUGIN_ROOT means a stable root, so link instead of copy ---
sandbox
mkdir -p "$SB/plugin"; cp "$WT_SRC" "$SB/plugin/wt"; chmod +x "$SB/plugin/wt"
HERDR_PLUGIN_ROOT="$SB/plugin" "$WT_SRC" install >/dev/null 2>&1
ok "plugin root: installed as a symlink" "$(yes_no test -L "$(LBIN)")"
ok "plugin root: points at the plugin"   "$([ "$(readlink "$(LBIN)")" = "$SB/plugin/wt" ] && echo 1 || echo 0)"

# --- 6. uninstall removes what install added ---
sandbox
"$WT_SRC" install >/dev/null 2>&1
"$WT_SRC" uninstall all >/dev/null 2>&1
ok "uninstall: wt gone"          "$(yes_no test ! -e "$(LBIN)")"
ok "uninstall: claude skill gone" "$(yes_no test ! -d "$HOME/.claude/skills/wt")"
ok "uninstall: opencode block gone" \
   "$([ ! -s "$XDG_CONFIG_HOME/opencode/AGENTS.md" ] || ! grep -q 'wt:integration' "$XDG_CONFIG_HOME/opencode/AGENTS.md" && echo 1 || echo 0)"

# --- 7. Homebrew-shaped machine: co-locate with herdr, not ~/.local/bin ---
# The macOS case that motivated co-location: ~/.local/bin is off the default
# PATH, so landing there means wt is installed but not runnable.
sandbox
fake_herdr "$SB/opt/homebrew/bin"
export PATH="$SB/opt/homebrew/bin:$SB/stub:/usr/bin:/bin"
"$WT_SRC" install >/dev/null 2>&1
ok "homebrew: wt next to herdr"     "$(yes_no test -x "$SB/opt/homebrew/bin/wt")"
ok "homebrew: not in ~/.local/bin"  "$(yes_no test ! -e "$(LBIN)")"

# --- 8. HERDR_BIN_PATH wins over everything else ---
sandbox
fake_herdr "$SB/opt/homebrew/bin"
export PATH="$SB/opt/homebrew/bin:$SB/stub:/usr/bin:/bin"
mkdir -p "$SB/opt/explicit"
HERDR_BIN_PATH="$SB/opt/explicit" "$WT_SRC" install >/dev/null 2>&1
ok "HERDR_BIN_PATH: wins"           "$(yes_no test -x "$SB/opt/explicit/wt")"
ok "HERDR_BIN_PATH: herdr dir skipped" "$(yes_no test ! -e "$SB/opt/homebrew/bin/wt")"

# --- 9. an unwritable preferred dir must fall back, not fail ---
sandbox
fake_herdr "$SB/opt/ro/bin"
chmod a-w "$SB/opt/ro/bin"
export PATH="$SB/opt/ro/bin:$SB/stub:/usr/bin:/bin"
out=$("$WT_SRC" install 2>&1)
ok "unwritable dir: fell back to ~/.local/bin" "$(yes_no test -x "$(LBIN)")"
ok "unwritable dir: integrations still installed" "$(yes_no grep -q 'claude: installed' <<<"$out")"
chmod u+w "$SB/opt/ro/bin"

# --- 10. a stale copy in another candidate dir must not shadow the new one ---
sandbox
cp "$WT_SRC" "$(LBIN)"; chmod +x "$(LBIN)"     # old install, ~/.local/bin
fake_herdr "$SB/opt/homebrew/bin"
export PATH="$SB/opt/homebrew/bin:$SB/stub:/usr/bin:/bin"
"$WT_SRC" install >/dev/null 2>&1
ok "prune: new install next to herdr" "$(yes_no test -x "$SB/opt/homebrew/bin/wt")"
ok "prune: stale copy removed"        "$(yes_no test ! -e "$(LBIN)")"

# --- 11. uninstall sweeps candidate dirs, not just ~/.local/bin ---
"$WT_SRC" uninstall all >/dev/null 2>&1
ok "uninstall: co-located wt removed" "$(yes_no test ! -e "$SB/opt/homebrew/bin/wt")"

# --- 12. the managed block upgrades in place and spares user content ---
sandbox
mkdir -p "$XDG_CONFIG_HOME/opencode"
printf 'my notes\n\n<!-- wt:integration v1 -->\nOLD\n<!-- /wt:integration -->\n' \
  > "$XDG_CONFIG_HOME/opencode/AGENTS.md"
"$WT_SRC" install opencode >/dev/null 2>&1
f="$XDG_CONFIG_HOME/opencode/AGENTS.md"
ok "upgrade: exactly one block"   "$([ "$(grep -c 'wt:integration v' "$f")" = 1 ] && echo 1 || echo 0)"
ok "upgrade: marker bumped"       "$(yes_no grep -q "wt:integration v$(sed -n 's/^WT_INTEGRATION_VERSION=//p' "$WT_SRC")" "$f")"
ok "upgrade: old content gone"    "$(grep -q '^OLD$' "$f" && echo 0 || echo 1)"
ok "upgrade: user content kept"   "$(yes_no grep -qx 'my notes' "$f")"

# --- safety net -------------------------------------------------------------
# If isolation ever breaks, wt's pruner eats the caller's own install. Prove it
# did not, using the PATH the suite started with rather than the sandbox one.
if [ -n "$REAL_WT" ]; then
  PATH="$ORIG_PATH"
  now=$(command -v wt 2>/dev/null || true)
  ok "SANDBOX LEAK CHECK: caller's wt intact" \
     "$([ "$now" = "$REAL_WT" ] && [ -e "$REAL_WT" ] && echo 1 || echo 0)"
  ok "SANDBOX LEAK CHECK: caller's wt unchanged" \
     "$([ "$(readlink "$REAL_WT" 2>/dev/null || echo copy)" = "$REAL_WT_TARGET" ] && echo 1 || echo 0)"
fi

printf '\nTOTAL passed=%d failed=%d\n' "$pass" "$fail"
[ "$fail" = 0 ]
