#!/bin/bash
# Runs in the container of the Gitea probe: Gitea, the app and the person who uses both. LGTM_RELAYS names one relay for each notifier.
set -euo pipefail
build=$HOME/build
mkdir -p "$HOME/stand"
cmp /repo/Package.resolved "$build/Package.resolved"
cp -r /repo/Package.swift /repo/README.md /repo/Sources /repo/Tests "$build/"
cd "$build"
test=withTheImage
[ "$LGTM_SETUP" = file ] || test=withAQRCode
result=0
LGTM_STAND=$HOME/stand LGTM_GITEA=/usr/local/bin/gitea swift test --disable-automatic-resolution --filter "EndToEndTests/$test" > "$HOME/log" 2>&1 || result=$?
grep -E "error:|recorded an issue|Fatal|Expectation|Test run with|$test|^STEP" "$HOME/log" | sort -u || true
[ "$result" = 0 ] || exit "$result"
# Green without this test would be worthless.
grep -q "$test() passed" "$HOME/log"
