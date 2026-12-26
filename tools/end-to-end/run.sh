#!/bin/bash
# The finished image from the first start to a notification: set up with the compose block from the README, with a real Gitea and a stand-in for the relay.
#
#   tools/end-to-end/run.sh <image> <gitea-probe-image>
#
# ENGINE=docker uses Docker instead of Podman. Everything it creates is called lgtm-e2e-<number>-… and is gone afterwards.
set -euo pipefail
image=$1 stand_image=$2 engine=${ENGINE:-podman}
python=docker.io/library/python:3.14-alpine@sha256:9d944bbbe74e157fd2489f44c5217fdf29c5edde90a11f1a99626570ae0ce193
repo=$(cd "$(dirname "$0")/../.." && pwd) name=lgtm-e2e-$$ work=$(mktemp -d)
compose() { (cd "$work/lgtm-notifier" && "$engine" compose -p "$name" "$@"); }
stand() { "$engine" exec -i "$name-stand" "$@"; }
cleanup() {
    [ ! -f "$work/lgtm-notifier/compose.yaml" ] || compose down -v -t 1 >/dev/null 2>&1 || true
    # In this order, because the relay uses the network of the other one. Python does not end by itself when asked to.
    "$engine" kill "$name-relay" >/dev/null 2>&1 || true
    "$engine" rm -f "$name-relay" >/dev/null 2>&1 || true
    "$engine" rm -f "$name-stand" >/dev/null 2>&1 || true
    "$engine" network rm "$name" >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

# An authority of our own, like many companies have one. So CA_FILE gets tested as well.
mkdir "$work/certs"
(cd "$work/certs"
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -keyout ca.key -out ca.crt -subj "/CN=Test authority" -addext basicConstraints=critical,CA:true
    openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj "/CN=relay.test"
    openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -out server.crt -extfile <(echo "subjectAltName=DNS:relay.test,DNS:git.test")
) >/dev/null 2>&1

# Without a way out: whatever the notifier needs has to be here.
"$engine" network create --internal "$name" >/dev/null
"$engine" run -d --name "$name-stand" --network "$name" --network-alias relay.test --network-alias git.test --memory 6g \
    -v "$repo:/repo:ro" "$stand_image" bash /repo/tools/end-to-end/stand.sh >/dev/null
"$engine" run -d --name "$name-relay" --network "container:$name-stand" --memory 256m \
    -v "$work/certs:/certs:ro" -v "$repo/tools/end-to-end/relay.py:/relay.py:ro" "$python" python -u /relay.py >/dev/null

# The way the README says it. Only what the test needs is different, and that is in a file of its own.
mkdir -m 700 "$work/lgtm-notifier"; mkdir -m 755 "$work/lgtm-notifier/secrets"
sed -n '/^   ```yaml$/,/^   ```$/p' "$repo/README.md" | sed '1d;$d;s/^   //' > "$work/lgtm-notifier/compose.yaml"
grep -q '^  lgtm-notifier:' "$work/lgtm-notifier/compose.yaml"
cat > "$work/lgtm-notifier/compose.override.yaml" <<Y
services:
  lgtm-notifier:
    image: $image
    pull_policy: never
    environment: { CA_FILE: /secrets/ca.crt, CHECK_EVERY: "15" }
    healthcheck: { interval: 5s, start_period: 20s }
networks:
  default: { name: $name, external: true }
Y
cp "$work/certs/ca.crt" "$work/lgtm-notifier/secrets/"
secrets() { for f in "$@"; do stand cat "/home/probe/stand/$f" > "$work/lgtm-notifier/secrets/$f"; done; }

# The test plays the person with the iPhone. For everything on this machine it leaves a word here.
while [ "$("$engine" inspect -f '{{.State.Running}}' "$name-stand")" = true ]; do
    word=$(stand cat /home/probe/stand/ask 2>/dev/null || true)
    case $word in
        "") sleep 0.5; continue ;;
        up) secrets gitea-token setup-code; reply=$(compose up -d 2>&1) ;;
        recreate) reply=$(compose up -d --force-recreate 2>&1) ;;
        token) secrets gitea-token; reply=done ;;
        health) reply=$("$engine" inspect -f '{{.State.Health.Status}}' "$name-lgtm-notifier-1") ;;
        log) reply=$(compose logs --no-color 2>&1) ;;
        *) echo "Unknown: $word" >&2; exit 1 ;;
    esac
    stand sh -c 'cd /home/probe/stand && cat > answer.new && rm ask && mv answer.new answer' <<< "$reply"
done
"$engine" logs "$name-stand" 2>&1 | tail -40
[ "$("$engine" inspect -f '{{.State.ExitCode}}' "$name-stand")" = 0 ]
