#!/bin/sh
# The second half of the comparison with the app: Rust has to decide like Swift about everything that `ComparisonTests` in the app wrote down.
# `werkzeuge/compare_notifier.sh` in the repository of the app does both halves and calls this one: compare.sh <file>
set -eu
file=$(realpath "$1"); cd "$(dirname "$0")/../../notifier"
COMPARISON_FILE=$file cargo test --offline --locked --test comparison -- --include-ignored --nocapture
