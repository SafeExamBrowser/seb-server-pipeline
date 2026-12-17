#!/usr/bin/env bash
# The "Release dev images" button (dev-images.yml): builds one branch of each of the three repos
# for a test server outside the pipeline, and publishes the three under one name. Always all
# three, never one alone. See README.md.
#
#   dev-images.sh check
#       Checks the name the images get on Docker Hub ($NAME) and refuses those of the release
#       pipeline, so a dev image can never overwrite a release. Reads the newest commit of the
#       three branches and writes it to $GITHUB_OUTPUT (gui, server, sps), so every job builds
#       the same commits.
#   dev-images.sh target
#       Where the button publishes, as release.sh target.
#   dev-images.sh build
#       Builds the three, without pushing: if one doesn't build, none is published.
#   dev-images.sh push
#       Pushes the three (built a moment ago, so nothing is built twice).
#
# Env:
#   NAME              the name on Docker Hub (default dev-testing)
#   GUI_BRANCH, SERVER_BRANCH, SPS_BRANCH
#                     the branch of each repo (default development)
#   PUBLIC_NAMESPACE  repo variable, optional: where a rehearsal publishes (see release.sh)
#   REPOS             where the three repos are checked out (default: repos), as repos/<repo>
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source-path=SCRIPTDIR source=common.sh
. "$here/common.sh"

repos=${REPOS:-repos}

# The branch typed for an app.
branch_of() {
  local branch
  branch=$(input "$1" BRANCH)
  echo "${branch:-development}"
}

check_name() {
  local lower
  name=${NAME:-dev-testing}
  if [[ ! $name =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; then
    fail "'$name' can't be a name on Docker Hub: letters, digits, _ . and - (not first)," \
      "at most 128."
  fi
  # vX.Y.Z, vX.Y-stable and vX.Y-latest (anything starting with v and a digit) belong to the
  # release buttons. development, dev-x.y and <line>-tested are the pipeline's names on ghcr.
  lower=$(tr '[:upper:]' '[:lower:]' <<<"$name")
  if [[ $lower =~ ^v[0-9] || $lower =~ ^(latest|stable|development)$ || $lower =~ ^dev-[0-9] ||
    $lower =~ -tested$ ]]; then
    fail "'$name' is a name of the release pipeline. Take another one, e.g. dev-testing or" \
      "dev-<feature>."
  fi
}

check() {
  local app branch commit
  check_name
  for app in "${APPS[@]}"; do
    branch=$(branch_of "$app")
    commit=$(git ls-remote --heads "$(remote "$app")" "refs/heads/$branch" | cut -f1)
    if [[ ! $commit =~ ^[0-9a-f]{40}$ ]]; then
      fail "$app has no branch '$branch'."
    fi
    echo "$(short "$app")=$commit" >>"${GITHUB_OUTPUT:-/dev/stdout}"
    echo "$app: $branch is ${commit:0:8}"
  done
}

build() {
  local app
  check_name
  for app in "${APPS[@]}"; do
    echo "::group::Build $app ($(branch_of "$app"))"
    build_image "$repos/$app" "$(public_image "$app"):$name" "$(branch_of "$app")"
    echo "::endgroup::"
  done
}

push() {
  local app
  check_name
  say "### Released dev images \`$name\`"
  say
  for app in "${APPS[@]}"; do
    echo "::group::Push $app"
    build_image "$repos/$app" "$(public_image "$app"):$name" "$(branch_of "$app")" push
    echo "::endgroup::"
    say "- \`$(public_image "$app"):$name\`: branch \`$(branch_of "$app")\`," \
      "commit \`$(git -C "$repos/$app" rev-parse HEAD)\`, digest \`$built_digest\`"
  done
  say
  say "Not tested and not a real release. The next run with the same name overwrites them."
}

case ${1:-} in
  check) check ;;
  target) publish_target ;;
  build) build ;;
  push) push ;;
  *)
    echo "Usage: $0 check | target | build | push" >&2
    exit 2
    ;;
esac
