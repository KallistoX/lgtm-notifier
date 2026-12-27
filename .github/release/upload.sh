#!/bin/bash
# Uploads tested images as one list, without a version name. Prints the digest of the list.
# Refuses if packing has changed an image: the ID in the registry has to be the one that was tested.
#
#   upload.sh <name> <commit> <arch>=<image.tar>...
#
# They get the name candidate-<commit>. The run for the version finds them by it later, because the version is the same commit.
#
# The files come from `docker save` right after the tests. The ID is taken from the file, because what Docker itself calls the ID
# depends on how it stores images. Needs Podman and a login. PUBLISH_OPTIONS goes to `podman manifest push`.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
name=$1 commit=$2; shift 2
[[ $commit =~ ^[0-9a-f]{40}$ ]]
list=localhost/publish-candidate:$commit work=$(mktemp -d)
trap 'podman manifest rm "$list" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
podman manifest rm "$list" >/dev/null 2>&1 || true
podman manifest create "$list" >/dev/null
for image in "$@"; do
    arch=${image%%=*} file=${image#*=}
    id=$(tar -xOf "$file" manifest.json | jq -r '.[0].Config' | grep -oE '[0-9a-f]{64}')
    podman manifest add --arch "$arch" "$list" "docker-archive:$file" >/dev/null
    echo "$arch sha256:$id" >> "$work/tested"
done
# Docker's format, because the other one has no place for the health check.
# shellcheck disable=SC2086
podman manifest push --all --format v2s2 --digestfile "$work/digest" ${PUBLISH_OPTIONS:-} "$list" "docker://$name:candidate-$commit" >&2
python3 "$here/registry.py" images "$name" "$(cat "$work/digest")" | awk '{ print $1, $3 }' | sort > "$work/uploaded"
sort "$work/tested" | diff - "$work/uploaded" >&2 || { echo "An uploaded image is not the one that was tested" >&2; exit 1; }
cat "$work/digest"
