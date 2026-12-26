#!/bin/bash
# Puts one version on GitHub, as a single commit on top of the version before. The history from here never goes there.
#
#   tools/publish-to-github.sh <version>          the version, which GitHub then tests and publishes
#   tools/publish-to-github.sh --trial <commit>   the same tests on the branch `trial`, publishes nothing
#
# GITHUB_REMOTE is another address, for trying it out. DRY_RUN=1 shows what would be pushed.
set -euo pipefail
cd "$(dirname "$0")/.."
remote=${GITHUB_REMOTE:-git@github.com:KallistoX/lgtm-notifier.git}
export GIT_AUTHOR_NAME=KallistoX GIT_AUTHOR_EMAIL=49527204+KallistoX@users.noreply.github.com
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL

if [ "$1" = --trial ]; then
    source=$(git rev-parse --verify "$2^{commit}") branch=trial message="Trial of $(git rev-parse --short "$2")"
else
    version=$1 branch=main message="lgtm-notifier $1"
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
    # The tag from our Gitea counts, not one that only exists here.
    git fetch -q origin "refs/tags/$version:refs/tags/$version"
    source=$(git rev-parse --verify "refs/tags/$version^{commit}")
fi

# Everything except our own CI, which only works on our own machines.
index=$(mktemp -u); trap 'rm -f "$index"' EXIT
GIT_INDEX_FILE=$index git read-tree "$source"
GIT_INDEX_FILE=$index git rm -rfq --cached .gitea
tree=$(GIT_INDEX_FILE=$index git write-tree)

parent=()
if [ "$branch" = main ] && [ -n "$(git ls-remote "$remote" refs/heads/main)" ]; then
    git fetch -q --no-tags "$remote" refs/heads/main
    parent=(-p FETCH_HEAD)
fi
commit=$(git commit-tree "$tree" "${parent[@]}" -m "$message")
git log --stat --format='%h %an <%ae>%n%s' "$commit" | tail -n 40

# Nothing of the history here may be among it.
if git merge-base "$commit" "$source" >/dev/null; then echo "The commit is connected to the history here. Nothing pushed." >&2; exit 1; fi
if [ "$branch" = main ]; then refs=("$commit:refs/heads/main" "$commit:refs/tags/$version"); else refs=("+$commit:refs/heads/trial"); fi
git push --atomic ${DRY_RUN:+--dry-run} "$remote" "${refs[@]}"
