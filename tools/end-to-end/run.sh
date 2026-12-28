#!/bin/bash
# The finished image from the first start to a notification: set up with the compose block from the README, with a real Gitea and a stand-in for the relay.
#
#   tools/end-to-end/run.sh <image> <rust-tests-image> [<another-image>]
#
# With another image, a second notifier runs beside the first one, with that image and a relay of its own. Both have to send the same. And each new container
# changes to the image of the other one, on the same volume: there, and later back again.
#
# With SETUP=qr-code, the notifier starts without a setup code and gets it through `lgtm-notifier pair`. Only up to the first notification.
#
# ENGINE=docker uses Docker instead of Podman. Everything it creates is called lgtm-e2e-<number>-… and is gone afterwards.
set -euo pipefail
setup=${SETUP:-file}
case $setup:$# in
    file:2 | file:3 | qr-code:2) ;;
    *) echo "SETUP is file with one or two images, or qr-code with one" >&2; exit 1 ;;
esac
images=("$1" ${3:+"$3"}) relays=(relay.test beside.test) stand_image=$2 engine=${ENGINE:-podman}
python=docker.io/library/python:3.14-alpine@sha256:9d944bbbe74e157fd2489f44c5217fdf29c5edde90a11f1a99626570ae0ce193
repo=$(cd "$(dirname "$0")/../.." && pwd) name=lgtm-e2e-$$ work=$(mktemp -d)
compose() { local n=$1; shift; (cd "$work/$n/lgtm-notifier" && "$engine" compose -p "$name-$n" "$@"); }
stand() { "$engine" exec -i "$name-stand" "$@"; }
cleanup() {
    for n in "${!images[@]}"; do [ ! -f "$work/$n/lgtm-notifier/compose.yaml" ] || compose "$n" down -v -t 1 >/dev/null 2>&1 || true; done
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
    openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -out server.crt -extfile <(echo "subjectAltName=DNS:relay.test,DNS:beside.test,DNS:git.test")
) >/dev/null 2>&1

# Without a way out: whatever the notifier needs has to be here.
"$engine" network create --internal "$name" >/dev/null
"$engine" run -d --name "$name-stand" --network "$name" --network-alias relay.test --network-alias beside.test --network-alias git.test --memory 6g \
    -e LGTM_SETUP="$setup" -e LGTM_RELAYS="${relays[*]:0:${#images[@]}}" \
    -v "$repo/tools/end-to-end/stand.sh:/stand.sh:ro" "$stand_image" bash /stand.sh >/dev/null
"$engine" run -d --name "$name-relay" --network "container:$name-stand" --memory 256m \
    -v "$work/certs:/certs:ro" -v "$repo/tools/end-to-end/relay.py:/relay.py:ro" \
    -v "$repo/samples/pairing.json:/pairing.json:ro" "$python" python -u /relay.py >/dev/null

# The way the README says it. Only what the test needs is different, and that is in a file of its own.
folder() {
    local folder=$work/$1/lgtm-notifier
    mkdir "$work/$1"; mkdir -m 700 "$folder"; mkdir -m 755 "$folder/secrets"
    sed -n '/^   ```yaml$/,/^   ```$/p' "$repo/README.md" | sed '1d;$d;s/^   //' > "$folder/compose.yaml"
    grep -q '^  lgtm-notifier:' "$folder/compose.yaml"
    cat > "$folder/compose.override.yaml" <<Y
services:
  lgtm-notifier:
    image: ${images[$1]}
    pull_policy: never
    environment: { CA_FILE: /secrets/ca.crt, CHECK_EVERY: "15", RELAY: relay.test }
    healthcheck: { interval: 5s, start_period: 20s }
networks:
  default: { name: $name, external: true }
Y
    cp "$work/certs/ca.crt" "$folder/secrets/"
}
for n in "${!images[@]}"; do folder "$n"; done
secret() { for n in "${!images[@]}"; do stand cat "/stand/$1${2:+-${relays[$n]}}" > "$work/$n/lgtm-notifier/secrets/$1"; done; }
each() { for n in "${!images[@]}"; do compose "$n" "$@" 2>&1; done; }
# Each notifier gets the image of the other one.
change() {
    images=("${images[@]:1}" "${images[0]}")
    for n in "${!images[@]}"; do
        sed -i "s|^    image: .*|    image: ${images[$n]}|" "$work/$n/lgtm-notifier/compose.override.yaml"
        echo "${relays[$n]}: now with ${images[$n]}"
    done
}

# The test plays the person with the iPhone. For everything on this machine it leaves a word here.
while [ "$("$engine" inspect -f '{{.State.Running}}' "$name-stand")" = true ]; do
    word=$(stand cat /stand/ask 2>/dev/null || true)
    case $word in
        "") sleep 0.5; continue ;;
        up) secret gitea-token; [ "$setup" = qr-code ] || secret setup-code each; reply=$(each up -d) ;;
        # Runs until the test has played the app. The test only gets what is on the screen.
        pair)
            compose 0 exec -T lgtm-notifier /lgtm-notifier pair > "$work/screen" 2>&1 & pairing=$!
            for _ in {1..60}; do grep -q '^lgtm-notifier://' "$work/screen" && break; sleep 0.5; done
            reply=$(cat "$work/screen") ;;
        paired) result=0; wait "$pairing" || result=$?; reply=$(cat "$work/screen"; echo "result $result") ;;
        recreate) change; reply=$(each up -d --force-recreate) ;;
        token) secret gitea-token; reply=done ;;
        health) reply=$(for n in "${!images[@]}"; do "$engine" inspect -f '{{.State.Health.Status}}' "$name-$n-lgtm-notifier-1"; done) ;;
        log) reply=$(each logs --no-color) ;;
        # If the test has ended just now, Docker writes that here instead of a word.
        *) [ "$("$engine" inspect -f '{{.State.Running}}' "$name-stand")" = true ] || continue; echo "Unknown: $word" >&2; exit 1 ;;
    esac
    stand sh -c 'cd /stand && cat > answer.new && rm ask && mv answer.new answer' <<< "$reply"
done
"$engine" logs "$name-stand" 2>&1 | tail -40
[ "$("$engine" inspect -f '{{.State.ExitCode}}' "$name-stand")" = 0 ]
