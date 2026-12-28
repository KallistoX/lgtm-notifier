#!/bin/bash
# Runs in the image of the Rust tests: Gitea, the app and the person who uses both, in notifier/tests/end_to_end.rs. LGTM_RELAYS names one relay for each
# notifier.
set -euo pipefail
mkdir -p /stand
cd /build/notifier
test=with_the_image
[ "$LGTM_SETUP" = file ] || test=with_a_qr_code
end_to_end() { LGTM_STAND=/stand timeout "$1" cargo test --offline --locked --test end_to_end "${@:2}" 2>&1; }
end_to_end 1200 --no-run
end_to_end 360 -- --ignored --exact --nocapture "$test" | tee /log
# Green without this test would be worthless.
grep -q '^test result: ok\. 1 passed' /log
