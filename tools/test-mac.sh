#!/bin/bash
# `swift test` on a Mac, also for a program that runs in a sandbox: tools/test-mac.sh [--filter X]
set -euo pipefail
cd "$(dirname "$0")/.."
# Outside of the repository, because in a sandbox git may not be allowed to create one inside of it. One folder for each checkout.
tmp=${TMPDIR:-/tmp}
build=${tmp%/}/lgtm-notifier-$(pwd -P | cksum | cut -d' ' -f1)
mkdir -p "$build"
# Swift puts packages into a sandbox of its own, and macOS refuses one inside another. Only then it goes without.
switches=()
sandbox-exec -p '(version 1)(allow default)' true 2>/dev/null || switches=(--disable-sandbox)
# The empty list needs this form in the old bash of macOS.
if ! swift test ${switches[@]+"${switches[@]}"} --scratch-path "$build" --disable-automatic-resolution "$@" > "$build/log" 2>&1; then
  grep -E 'error:|recorded an issue|Fatal|Test run with' "$build/log" | sort -u | head -40 >&2 || tail -n 20 "$build/log" >&2
  echo "Failed, more in $build/log" >&2
  exit 1
fi
# Green without a single test would be worthless.
grep -E 'Test run with [1-9][0-9]* tests? .*passed' "$build/log" || { echo "No test ran, more in $build/log" >&2; exit 1; }
