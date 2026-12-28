#!/bin/bash
# Runs in the container: every test, including the Gitea probe. /repo is this repository, read-only.
set -euo pipefail
build=$HOME/build
# Whoever changes the packages has to build the image again.
cmp /repo/Package.resolved "$build/Package.resolved"
# Everything, because the tests also read the cases, the code in Rust and the README. A list of folders would lack the next new one.
# Not "." itself: On a folder shared with a Mac its time can change while tar reads it, and then tar gives up. A file that changes still stops it.
find /repo -mindepth 1 -maxdepth 1 ! -name .git ! -name .build ! -name .claude -printf '%P\0' \
  | tar -C /repo --exclude=notifier/target --exclude=.claude --null -cf - -T - | tar -C "$build" -xf -
cd "$build"
gitea --version
result=0
LGTM_GITEA=/usr/local/bin/gitea swift test --disable-automatic-resolution > "$build/log" 2>&1 || result=$?
# What Gitea answers where the app gets along with every answer.
grep -E '^PROBE ' "$build/log" || true
grep -E 'error:|recorded an issue|Fatal|Suite ProbeTests|Test run with' "$build/log" | sort -u || true
# After a crash none of the lines above say where it was. The thread that crashed comes first, the other threads after it are more than 150 lines.
[ "$result" = 0 ] || { grep -a -m 1 -A 80 'Program crashed' "$build/log" || true; tail -n 150 "$build/log"; exit "$result"; }
# Without the probe, green would be worthless.
grep -q 'Suite ProbeTests passed' "$build/log"
