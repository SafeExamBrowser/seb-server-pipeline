# shellcheck shell=bash
# What the scripts share: reading and copying images, the three of a line as a set, and the
# pipeline's notes. Source it, don't run it. See README.md.
#
# The notes are small JSON files on the branch `data` of this repo, written only by these scripts,
# as the release App (ruleset rulesets/pipeline/data.json):
#   nightly/<line>/<key>.json    three images that ran together in the nightly e2e, and the result
#   versions/<version>.json      the three images a version belongs to
#   rehearsal/versions/…         the same for a rehearsal (see release.sh)
# <key> is the start of the three digests, in the order of APPS.
#
# Runs with bash 3.2 too (macOS), so no associative arrays and no ${var,,}.

common_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source-path=SCRIPTDIR source=images.sh
. "$common_dir/images.sh"

summary=${GITHUB_STEP_SUMMARY:-/dev/null}

fail() {
  echo "::error::$*" >&2
  exit 1
}

# Writes a line to the log and the run's summary.
say() {
  echo "$*"
  echo "$*" >>"$summary"
}

# What a button got for one app: `input seb-server COMMIT` reads $SERVER_COMMIT, without stray
# spaces from copy and paste.
input() {
  local name value
  name="$(short "$1" | tr '[:lower:]' '[:upper:]')_$2"
  value=${!name:-}
  echo "${value//[[:space:]]/}"
}

# ---- Images ----

# The digest of an image, or nothing if it doesn't exist. Any other error (no access) stops.
digest_of() {
  local out
  if out=$(docker buildx imagetools inspect "$1" --format '{{.Manifest.Digest}}' 2>&1); then
    echo "$out"
  elif ! grep -qi 'not found' <<<"$out"; then
    fail "Can't read $1: $out"
  fi
}

# The commit an image was built from. Read by digest, so it belongs to exactly that image.
revision_of() {
  local revision
  revision=$(docker buildx imagetools inspect "$1" \
    --format '{{index .Image.Config.Labels "org.opencontainers.image.revision"}}') ||
    fail "Can't read $1."
  if [[ ! $revision =~ ^[0-9a-f]{40}$ ]]; then
    fail "$1 has no commit in its label org.opencontainers.image.revision." \
      "Images from the shared build have one."
  fi
  echo "$revision"
}

# Gives the image <name>@<digest> the name <to> too, and checks it arrived.
copy_image() {
  local from=$1 to=$2 now
  # --prefer-index=false copies the image as it is; otherwise a plain image gets wrapped in a new
  # index with a different digest.
  docker buildx imagetools create --prefer-index=false --tag "$to" "$from" ||
    fail "Copying to $to failed. Run it again: it continues where it stopped."
  now=$(digest_of "$to")
  if [[ $now != "${from#*@}" ]]; then
    fail "$to has another digest after copying (${now:-none}), not ${from#*@}."
  fi
}

# Builds the checkout in <dir> as <image>, with <branch>-<short sha> as the version, and pushes it
# if asked. Writes the digest of a pushed image to $built_digest.
#   build_image <dir> <image:tag> <branch> [push]
build_image() {
  local dir=$1 image=$2 branch=$3 push=${4:-} revision meta args=()
  revision=$(git -C "$dir" rev-parse HEAD)
  # One plain image instead of an index with attestations: ghcr-cleanup.sh can then safely delete
  # untagged versions, and copying the image by digest keeps the digest.
  args+=(--provenance=false --sbom=false --tag "$image")
  # revision: the commit, for the nightly e2e (the tests of that commit) and the release buttons
  # (git tags on it). source: links a ghcr package to its repo.
  args+=(--label "org.opencontainers.image.revision=$revision")
  args+=(--label "org.opencontainers.image.source=${GITHUB_SERVER_URL:-https://github.com}/$(owner)/$(basename "$dir")")
  # The servers compile their version in (<branch>-<sha>, as their tag builds did). Only passed
  # to a Dockerfile that takes it; the GUI's has no version.
  if grep -qE '^ARG VERSION( |=|$)' "$dir/Dockerfile"; then
    args+=(--build-arg "VERSION=$branch-${revision:0:7}")
  fi
  if [[ $push == push ]]; then
    meta=$(mktemp)
    args+=(--push --metadata-file "$meta")
  fi
  docker buildx build "${args[@]}" "$dir"
  if [[ $push == push ]]; then
    built_digest=$(jq -r '."containerimage.digest"' "$meta")
    rm -f "$meta"
    if [[ ! $built_digest =~ ^sha256:[0-9a-f]{64}$ ]]; then
      fail "Pushed $image, but the build reported no digest."
    fi
  fi
}

# Where the buttons publish: writes registry (host of the public images) and official (true for
# the official images, false for a rehearsal) to $GITHUB_OUTPUT.
publish_target() {
  local namespace official=true
  namespace=$(public_namespace)
  if [[ ! $namespace =~ ^([a-z0-9-]+(\.[a-z0-9-]+)+|localhost)(:[0-9]+)?(/[a-z0-9._-]+)+$ ]]; then
    fail "PUBLIC_NAMESPACE has to be a registry and an account like docker.io/<account>," \
      "not '$namespace'."
  fi
  if [[ $namespace != "$(official_namespace)" ]]; then
    official=false
    echo "::notice::Rehearsal: publishes to $namespace, git tags get the prefix rehearsal/." \
      "Remove the repo variable PUBLIC_NAMESPACE to publish to $(official_namespace)."
  fi
  {
    echo "registry=${namespace%%/*}"
    echo "official=$official"
  } >>"${GITHUB_OUTPUT:-/dev/stdout}"
}

# ---- Lines ----

# The branches of an app's repo.
branches() {
  git ls-remote --heads "$(remote "$1")" | sed 's|^.*refs/heads/||'
}

# The current release line: the newest dev-x.y that all three repos have. Nothing if there's none.
# A release line is replaced as soon as the next one exists in all three: the older ones aren't
# tested or released any more.
current_line() {
  local app mine all=''
  for app in "${APPS[@]}"; do
    mine=$(branches "$app") # stops here if a repo can't be read
    mine=$(grep -E '^dev-[0-9]+\.[0-9]+$' <<<"$mine" | sort -u) || true
    if [[ $app == "${APPS[0]}" ]]; then
      all=$mine
    else
      all=$(comm -12 <(echo "$all") <(echo "$mine"))
    fi
  done
  if [[ -n $all ]]; then
    sort -V <<<"$all" | tail -1
  fi
}

# ---- The three of a line, as a set ----

# Pins the three images of a line by digest and reads their commits: fills digests[] and
# revisions[], in the order of APPS. <name> is the line (newest builds) or <line>-tested.
#   pin_three <name> <what to say if one is missing>
pin_three() {
  local i image
  digests=()
  revisions=()
  for i in 0 1 2; do
    image="$(internal_image "${APPS[$i]}"):$1"
    digests[i]=$(digest_of "$image")
    if [[ -z ${digests[$i]} ]]; then
      fail "There's no $image: $2"
    fi
    revisions[i]=$(revision_of "$(internal_image "${APPS[$i]}")@${digests[$i]}")
  done
}

# The three as JSON: {"<app>": {"digest": …, "revision": …}, …}.
set_json() {
  local i out='{}'
  for i in 0 1 2; do
    out=$(jq -c --arg app "${APPS[$i]}" --arg digest "${digests[$i]}" --arg revision "${revisions[$i]}" \
      '. + {($app): {digest: $digest, revision: $revision}}' <<<"$out")
  done
  echo "$out"
}

# The other way round: fills digests[] and revisions[] from that JSON.
load_set() {
  local i
  digests=()
  revisions=()
  for i in 0 1 2; do
    digests[i]=$(jq -r --arg app "${APPS[$i]}" '.[$app].digest' <<<"$1")
    revisions[i]=$(jq -r --arg app "${APPS[$i]}" '.[$app].revision' <<<"$1")
    if [[ ! ${digests[$i]} =~ ^sha256:[0-9a-f]{64}$ || ! ${revisions[$i]} =~ ^[0-9a-f]{40}$ ]]; then
      fail "Can't read the three images from '$1'."
    fi
  done
}

# The file name of the three in the notes.
set_key() {
  echo "${digests[0]:7:12}-${digests[1]:7:12}-${digests[2]:7:12}"
}

# Whether the note on stdin is about exactly the pinned three.
same_three() {
  jq -e --argjson set "$(set_json)" '.images == $set' >/dev/null
}

# ---- The notes (branch data) ----

data_ref=refs/pipeline/data

# Git in the checkout of this repo. Its origin is where the branch lives, and its credentials
# have to be the release App's to write.
data_git() {
  git -C "${DATA_REPO:-$common_dir/..}" "$@"
}

# Reads the branch as it is now. Before the first note there's no branch, and nothing to read.
data_fetch() {
  local status=0
  data_git ls-remote --exit-code --heads origin "${DATA_BRANCH:-data}" >/dev/null 2>&1 || status=$?
  case $status in
    0)
      data_git fetch --quiet --no-tags origin "+refs/heads/${DATA_BRANCH:-data}:$data_ref" ||
        fail "Can't read the branch ${DATA_BRANCH:-data} of this repo."
      ;;
    2) data_git update-ref -d "$data_ref" 2>/dev/null || true ;;
    *) fail "Can't reach this repo to read the branch ${DATA_BRANCH:-data}." ;;
  esac
}

# A note, or nothing if there's none.
data_read() {
  if data_git cat-file -e "$data_ref:$1" 2>/dev/null; then
    data_git show "$data_ref:$1"
  fi
}

# The notes in a folder, the one written last first.
data_list() {
  if data_git rev-parse --quiet --verify "$data_ref" >/dev/null; then
    data_git log --format= --name-only "$data_ref" -- "$1/" | awk 'NF && !seen[$0]++'
  fi
}

# Writes stdin as the note <path>, as one commit, and pushes it. Returns 1 if that didn't work;
# then nothing changed. If another run wrote in between, it reads the branch again and retries.
#   data_write <path> <commit message>
data_write() {
  local path=$1 message=$2 blob index parent tree commit try
  blob=$(data_git hash-object -w --stdin) || return 1
  for try in 1 2 3; do
    data_fetch
    parent=$(data_git rev-parse --quiet --verify "$data_ref") || parent=''
    index=$(mktemp) || return 1
    rm -f "$index" # git creates the file itself
    if [[ -n $parent ]]; then
      GIT_INDEX_FILE=$index data_git read-tree "$parent" || return 1
    fi
    GIT_INDEX_FILE=$index data_git update-index --add --cacheinfo "100644,$blob,$path" || return 1
    tree=$(GIT_INDEX_FILE=$index data_git write-tree) || return 1
    rm -f "$index"
    if [[ -n $parent ]]; then
      commit=$(data_git commit-tree "$tree" -p "$parent" -m "$message") || return 1
    else
      commit=$(data_git commit-tree "$tree" -m "$message") || return 1
    fi
    if data_git push --quiet origin "$commit:refs/heads/${DATA_BRANCH:-data}"; then
      data_git update-ref "$data_ref" "$commit"
      return 0
    fi
    echo "Writing $path didn't work (try $try of 3)." >&2
  done
  return 1
}

# ---- The release App ----

# Notes and git tags are made in the release App's name.
as_release_app() {
  local bot id
  if [[ -z ${APP_SLUG:-} ]]; then
    fail "APP_SLUG is empty: the workflow passes the release App's name."
  fi
  bot="${APP_SLUG}[bot]"
  id=$(gh api "users/$bot" --jq .id) || fail "Can't find the GitHub user $bot."
  export GIT_AUTHOR_NAME=$bot GIT_AUTHOR_EMAIL="$id+$bot@users.noreply.github.com"
  export GIT_COMMITTER_NAME=$bot GIT_COMMITTER_EMAIL="$id+$bot@users.noreply.github.com"
}

# Where a run can be looked up: the link that goes into notes and tag messages.
run_url() {
  echo "${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}"
}
