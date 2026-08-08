#!/usr/bin/env bash
# Run every wt suite. Needs bash, git, jq — no Herdr, no network.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
rc=0
for t in "$HERE"/*_test.sh; do
  printf '\n== %s ==\n' "$(basename "$t")"
  bash "$t" || rc=1
done
[ "$rc" = 0 ] && printf '\nall suites passed\n' || printf '\nSUITES FAILED\n'
exit "$rc"
