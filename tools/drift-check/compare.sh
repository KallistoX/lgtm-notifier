#!/bin/sh
# The second half of the random comparison: Rust has to decide like Swift about everything that `ComparisonTests` wrote down.
#
#   COMPARISON_SEED=<commit> COMPARISON_FILE=<file> swift test --filter ComparisonTests
#   compare.sh <file>
set -eu
file=$(realpath "$1"); cd "$(dirname "$0")/../../notifier"
COMPARISON_FILE=$file cargo test --offline --locked --test comparison -- --include-ignored --nocapture
