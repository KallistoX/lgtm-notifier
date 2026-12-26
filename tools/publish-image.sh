#!/bin/bash
# Publishes tested images for several kinds of processors under one name, as X.Y.Z, X.Y and X. Prints the digest.
#
#   tools/publish-image.sh <name> <version> <image.tar>...
#
# The files come from `docker save`. Needs Podman and a login for the registry. PUBLISH_OPTIONS goes to `podman manifest push`.
set -euo pipefail
name=$1 version=$2; shift 2
[[ $version =~ ^([0-9]+)\.([0-9]+)\.[0-9]+$ ]]
list=localhost/lgtm-notifier-publish:$version work=$(mktemp -d)
trap 'podman manifest rm "$list" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
podman manifest rm "$list" >/dev/null 2>&1 || true
podman manifest create "$list" >/dev/null
for file in "$@"; do podman manifest add "$list" "docker-archive:$file" >/dev/null; done
# Docker's format, because the other one has no place for the health check. The exact version comes last: once it is there, everything is.
for tag in "${BASH_REMATCH[1]}" "${BASH_REMATCH[1]}.${BASH_REMATCH[2]}" "$version"; do
    # shellcheck disable=SC2086
    podman manifest push --all --format v2s2 --digestfile "$work/digest" ${PUBLISH_OPTIONS:-} "$list" "docker://$name:$tag" >&2
done
cat "$work/digest"
