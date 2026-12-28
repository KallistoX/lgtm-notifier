#!/bin/bash
# Runs in the container: every test, including the Gitea probe. /repo is this repository, read-only.
set -euo pipefail
build=$HOME/build
# Whoever changes the packages has to build the image again.
cmp /repo/Package.resolved "$build/Package.resolved"
# Everything, because the tests also read the cases, the code in Rust and the README. A list of folders would lack the next new one.
tar -C /repo --exclude=./.git --exclude=./.build --exclude=./notifier/target -cf - . | tar -C "$build" -xf -
cd "$build"
gitea --version
result=0
LGTM_GITEA=/usr/local/bin/gitea swift test --disable-automatic-resolution > "$build/log" 2>&1 || result=$?
# What Gitea answers where the app gets along with every answer.
grep -E '^PROBE ' "$build/log" || true
grep -E 'error:|recorded an issue|Fatal|Suite ProbeTests|Test run with' "$build/log" | sort -u || true
# After a crash none of the lines above say where it was.
[ "$result" = 0 ] || { tail -n 150 "$build/log"; exit "$result"; }
# Without the probe, green would be worthless.
grep -q 'Suite ProbeTests passed' "$build/log"
