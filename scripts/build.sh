#!/usr/bin/env bash
# The shared build (build.yml): builds the checkout of an app as one image and pushes it,
# privately, to ghcr under the branch name. The whole build is the app's own Dockerfile. This is
# the only place images of the pipeline get built: the nightly e2e and the release buttons only
# add names to an image built here. See README.md.
#
#   build.sh <dir>
#       Builds the checkout in <dir> and pushes it as ghcr.io/<owner>/<repo>:<branch>. Writes
#       image and digest to $GITHUB_OUTPUT. Builds nothing if the checkout isn't the newest
#       commit of the branch.
#
# Env:
#   GITHUB_REPOSITORY  the app's repo (the one that called build.yml)
#   BRANCH             the branch that was pushed
# Needs docker logged in to ghcr (packages: write).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source-path=SCRIPTDIR source=common.sh
. "$here/common.sh"

dir=${1:?Usage: $0 <dir>}
app=${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}
app=${app#*/}
branch=${BRANCH:?BRANCH is not set}
image="$(internal_image "$app"):$branch"

# The label org.opencontainers.image.source is made from the folder's name.
if [[ $(basename "$dir") != "$app" ]]; then
  fail "Check the app out into a folder called $app, not '$dir'."
fi

# Only the newest commit of the branch gets the branch's name. A run of an older commit that's
# started again (Actions › Re-run all jobs) would put the name back on an older build: the
# nightly e2e would test that one and the buttons release it. The run of the newest commit can
# be started again.
commit=$(git -C "$dir" rev-parse HEAD)
newest=$(git ls-remote "$(remote "$app")" "refs/heads/$branch" | cut -f1) ||
  fail "Can't read the branch $branch of $app."
if [[ -z $newest ]]; then
  fail "$app has no branch $branch."
fi
if [[ $commit != "$newest" ]]; then
  echo "::warning::Not built: ${commit:0:8} isn't the newest commit of $branch any more" \
    "(that's ${newest:0:8}). Only the newest gets the name $image."
  {
    echo "### Not built"
    echo
    echo "\`${commit:0:8}\` isn't the newest commit of \`$branch\` any more (that's" \
      "\`${newest:0:8}\`). Only the newest commit gets the name \`$image\`."
  } >>"$summary"
  exit 0
fi

build_image "$dir" "$image" "$branch" push

{
  echo "image=$image"
  echo "digest=$built_digest"
} >>"${GITHUB_OUTPUT:-/dev/stdout}"
{
  echo "### Built \`$image\`"
  echo
  echo "- digest: \`$built_digest\`"
  echo "- commit: \`$(git -C "$dir" rev-parse HEAD)\`"
} >>"$summary"
