#!/bin/bash
# Known holes in uploaded images, each architecture on its own. A CRITICAL with a fix stops the release.
#
#   scan.sh <name> <arch>=<digest>...
#
# An image in which trivy sees no packages at all stops it too: a static program has to bring a list of its packages (*.cdx.json), otherwise every
# scan would be green. Login: TRIVY_USERNAME and TRIVY_PASSWORD.
set -euo pipefail
name=$1; shift
version=0.73.0 sum=2edd39da482bb4e9831962487b68f68e3928ec3137794757f54d00383d79547b
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
curl -fsSL --retry 3 --max-time 120 -o "$work/trivy.tar.gz" "https://github.com/aquasecurity/trivy/releases/download/v${version}/trivy_${version}_Linux-64bit.tar.gz"
echo "$sum  $work/trivy.tar.gz" | sha256sum -c --quiet -
tar -xzf "$work/trivy.tar.gz" -C "$work" trivy
bad=0
for image in "$@"; do
    arch=${image%%=*} digest=${image#*=}
    "$work/trivy" image --quiet --image-src remote --platform "linux/$arch" --scanners vuln --ignore-unfixed --list-all-pkgs --format json \
        -o "$work/$arch.json" "$name@$digest"
    packages=$(jq '[.Results[]?.Packages[]?] | length' "$work/$arch.json")
    holes=$(jq -r '.Results[]?.Vulnerabilities[]? | select(.Severity == "CRITICAL") | "  \(.VulnerabilityID) \(.PkgName) \(.InstalledVersion), fixed in \(.FixedVersion)"' "$work/$arch.json")
    echo "$arch: $packages packages, ${holes:+CRITICAL with a fix:}${holes:-no CRITICAL with a fix}"
    [ "$packages" -gt 0 ] || { echo "$arch: trivy sees no packages, so this scan proves nothing" >&2; bad=1; }
    [ -z "$holes" ] || bad=1
done
exit "$bad"
