#!/usr/bin/env bash
# The rehearsal that needs no GitHub: runs the pipeline's scripts against a registry on localhost
# (in place of ghcr and Docker Hub) and local git repos (in place of the three repos and this
# one), and checks after every step that the names, tags and notes are where they should be.
#
#   rehearsal/rehearsal.sh [--keep]
#
# Needs docker (running), git and jq. Takes a few minutes. --keep leaves the registry
# (localhost:$REHEARSAL_PORT, default 5555) and the folder with the repos and logs in place to
# look at; without it everything is removed again. Ends with 0 only if every check passed.
#
# What it plays:
# - The three repos: tiny stand-ins with a Dockerfile, the branches development and dev-3.0 and
#   the git tags v3.0.0 to v3.0.2. The two servers carry their old tag workflow file.
# - A workflow run: a fresh checkout, then the scripts in the order the workflow calls them.
#   The nightly's test step isn't played: its outcome (success or failure) is passed in.
# - GitHub's API: rehearsal/bin/gh, which knows the two calls the release makes.
# - A run that stops halfway: rehearsal/bin/docker fails one chosen call, and a hook in a local
#   repo refuses one push.
#
# It can't reach the real projects: docker runs with an empty config (no logins), the wrapper
# refuses every call that names ghcr.io or docker.io, and the only git remotes are the local ones.
#
# What it doesn't cover: the workflow files themselves (triggers, permissions, tokens, checkouts),
# ghcr's and Docker Hub's access rules, the rulesets, and the nightly's test step.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
scripts=$root/scripts
port=${REHEARSAL_PORT:-5555}
registry=localhost:$port
container=seb-pipeline-rehearsal-registry
keep=false
if [[ ${1:-} == --keep ]]; then
  keep=true
fi

# ---- The stage ----

work=$(mktemp -d "${TMPDIR:-/tmp}/seb-pipeline-rehearsal.XXXXXX")
work=$(cd "$work" && pwd -P)
mkdir -p "$work"/{docker,state/workflows,remotes,runner,logs,src}

# docker without the user's logins, pointed at the same engine.
REHEARSAL_DOCKER=$(command -v docker)
DOCKER_HOST=${DOCKER_HOST:-$("$REHEARSAL_DOCKER" context inspect --format '{{.Endpoints.docker.Host}}')}
if [[ -d $HOME/.docker/cli-plugins ]]; then
  ln -s "$HOME/.docker/cli-plugins" "$work/docker/cli-plugins"
fi
export REHEARSAL_DOCKER DOCKER_HOST DOCKER_CONFIG=$work/docker REHEARSAL_STATE=$work/state
export PATH=$root/rehearsal/bin:$PATH

# git without the user's settings (signing, hooks, templates).
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=rehearsal GIT_AUTHOR_EMAIL=rehearsal@localhost
export GIT_COMMITTER_NAME=rehearsal GIT_COMMITTER_EMAIL=rehearsal@localhost

# What the workflows and GitHub would set.
export GITHUB_REPOSITORY_OWNER=rehearsal GITHUB_REPOSITORY=rehearsal/seb-server-pipeline
export GITHUB_SERVER_URL=https://github.invalid
export APP_SLUG=rehearsal-release GH_TOKEN=none
export GIT_BASE=$work/remotes
export INTERNAL_NAMESPACE=$registry/ghcr OFFICIAL_NAMESPACE=$registry/hub
export DATA_REPO=$work/runner/pipeline REPOS=$work/runner/repos
unset PUBLIC_NAMESPACE E2E_MODE RETEST LINE VERSION DRY_RUN NAME DATA_BRANCH \
  GUI_COMMIT SERVER_COMMIT SPS_COMMIT GUI_BRANCH SERVER_BRANCH SPS_BRANCH

# shellcheck source-path=SCRIPTDIR/../scripts source=../scripts/common.sh
. "$scripts/common.sh"
gui=${APPS[0]}
server=${APPS[1]}
sps=${APPS[2]}

cleanup() {
  if $keep; then
    echo
    echo "Kept: the registry $registry (docker rm --force $container) and $work"
  else
    "$REHEARSAL_DOCKER" rm --force "$container" >/dev/null 2>&1 || true
    # Where the docker daemon keeps what it builds under the name it was pushed as (Docker
    # Desktop does), the stand-in images are in the local image list too.
    "$REHEARSAL_DOCKER" image ls --format '{{.Repository}}:{{.Tag}}' 2>/dev/null |
      grep "^$registry/" | grep -v ':<none>$' |
      xargs "$REHEARSAL_DOCKER" image rm >/dev/null 2>&1 || true
    rm -rf "$work"
  fi
}
trap cleanup EXIT

"$REHEARSAL_DOCKER" rm --force "$container" >/dev/null 2>&1 || true
"$REHEARSAL_DOCKER" run --detach --name "$container" --publish "127.0.0.1:$port:5000" registry:3 >/dev/null
for _ in $(seq 30); do
  if curl --silent --fail --output /dev/null "http://$registry/v2/"; then
    break
  fi
  sleep 1
done
curl --silent --fail --output /dev/null "http://$registry/v2/" ||
  { echo "The registry on $registry didn't start." >&2; exit 1; }

# ---- Telling what happened ----

passed=0
wrong=0
n=0
status=0
said=''
errors=''

title() {
  echo
  echo "== $* =="
}

good() {
  passed=$((passed + 1))
  echo "  ok     $*"
}

bad() {
  wrong=$((wrong + 1))
  keep=true
  echo "  WRONG  $*"
}

# The last step had to work.
worked() {
  if [[ $status == 0 ]]; then
    good "$1"
  else
    bad "$1 (it failed: ${errors:-see $work/logs/$n.err})"
  fi
}

# The last step had to refuse, with <text> in what it said.
refused() {
  if [[ $status != 0 && $errors == *"$2"* ]]; then
    good "$1"
  else
    bad "$1 (status $status, said: ${errors:-nothing}; log $work/logs/$n.err)"
  fi
}

# The last step had to work and say <text>.
says() {
  if [[ $status == 0 && $said == *"$2"* ]]; then
    good "$1"
  else
    bad "$1 (status $status, said: ${said:-nothing}; log $work/logs/$n.err)"
  fi
}

# Two values have to be the same, or to differ.
is() {
  if [[ -n $2 && $2 == "$3" ]]; then
    good "$1"
  else
    bad "$1 (is '${2:-nothing}', should be '$3')"
  fi
}

isnt() {
  if [[ $2 != "$3" ]]; then
    good "$1"
  else
    bad "$1 (both are '$2')"
  fi
}

none() {
  if [[ -z $2 ]]; then
    good "$1"
  else
    bad "$1 (there's '$2')"
  fi
}

# What the last step wrote to the run's summary, the lines with <text>.
show() {
  grep -F -- "$1" <<<"$said" | sed 's/^/           /' || true
}

# ---- Reading the state ----

ghcr() { # app name
  digest_of "$(internal_image "$1"):$2"
}

hub() { # app name
  digest_of "$(public_image "$1"):$2"
}

label() { # image label
  "$REHEARSAL_DOCKER" buildx imagetools inspect "$1" --format "{{index .Image.Config.Labels \"$2\"}}"
}

tag() { # app tag
  git -C "$GIT_BASE/$1.git" rev-parse --quiet --verify "refs/tags/$2^{commit}" || true
}

tip() { # app branch
  git -C "$GIT_BASE/$1.git" rev-parse --quiet --verify "refs/heads/$2" || true
}

three() { # name: the three internal digests in one line
  echo "$(ghcr "$gui" "$1") $(ghcr "$server" "$1") $(ghcr "$sps" "$1")"
}

three_hub() {
  echo "$(hub "$gui" "$1") $(hub "$server" "$1") $(hub "$sps" "$1")"
}

three_tags() {
  echo "$(tag "$gui" "$1") $(tag "$server" "$1") $(tag "$sps" "$1")"
}

# ---- Playing GitHub ----

# Runs one script the way a workflow step would. Leaves its status in $status, what it wrote to
# the log and the summary in $said and its ::error:: lines in $errors.
step() {
  n=$((n + 1))
  status=0
  : >"$work/output"
  GITHUB_RUN_ID=$n GITHUB_OUTPUT=$work/output GITHUB_STEP_SUMMARY=/dev/null \
    "$@" >"$work/logs/$n.out" 2>"$work/logs/$n.err" || status=$?
  said=$(cat "$work/logs/$n.out")
  errors=$(grep '^::error::' "$work/logs/$n.err" || true)
}

# A fresh runner's checkouts.
checkout_pipeline() {
  rm -rf "$DATA_REPO"
  git clone --quiet "$GIT_BASE/seb-server-pipeline.git" "$DATA_REPO" 2>/dev/null
}

checkout_three() { # branch
  local app
  rm -rf "$REPOS"
  mkdir -p "$REPOS"
  for app in "${APPS[@]}"; do
    git clone --quiet --branch "$1" "$GIT_BASE/$app.git" "$REPOS/$app"
  done
}

# A stand-in repo: a Dockerfile, the workflow files the release looks at, three old releases.
make_repo() {
  local app=$1 src=$work/src/$1 z
  git init --quiet --bare --initial-branch development "$GIT_BASE/$app.git"
  git init --quiet --initial-branch development "$src"
  git -C "$src" remote add origin "$GIT_BASE/$app.git"
  mkdir -p "$src/.github/workflows"
  if [[ $app == "$gui" ]]; then
    printf 'FROM scratch\nCOPY app.txt /app.txt\n' >"$src/Dockerfile"
  else
    # The servers take the version, as their real Dockerfiles do.
    # shellcheck disable=SC2016 # $VERSION is for docker
    printf 'FROM scratch\nARG VERSION\nLABEL rehearsal.version=$VERSION\nCOPY app.txt /app.txt\n' >"$src/Dockerfile"
  fi
  printf 'name: Image\non:\n  push:\n    branches: [development, "dev-[0-9]*"]\n' >"$src/.github/workflows/image.yml"
  case $app in
    "$server") old=buildReporting.yml ;;
    "$sps") old=build.yml ;;
    *) old='' ;;
  esac
  if [[ -n $old ]]; then
    printf "name: build\non:\n  push:\n    branches:\n      - '**'\n    tags:\n      - '**'\n" >"$src/.github/workflows/$old"
  fi
  echo "$app" >"$src/app.txt"
  git -C "$src" add -A
  git -C "$src" commit --quiet -m "Start"
  git -C "$src" checkout --quiet -b dev-3.0
  for z in 0 1 2; do
    echo "3.0.$z" >>"$src/app.txt"
    git -C "$src" commit --quiet -am "3.0.$z"
    git -C "$src" tag --annotate -m "v3.0.$z" "v3.0.$z"
  done
  git -C "$src" push --quiet origin development dev-3.0 --tags

  # The hook that refuses one push when the rehearsal asks for it.
  cat >"$GIT_BASE/$app.git/hooks/pre-receive" <<EOF
#!/bin/sh
if [ -f "$REHEARSAL_STATE/refuse-push-$app" ]; then
  rm -f "$REHEARSAL_STATE/refuse-push-$app"
  echo "rehearsal: refused this push, to rehearse a run that stops here." >&2
  exit 1
fi
EOF
  chmod +x "$GIT_BASE/$app.git/hooks/pre-receive"
}

# A commit on a branch of a stand-in repo, as a merged PR would leave it.
change() { # app branch
  local src=$work/src/$1
  git -C "$src" checkout --quiet "$2"
  git -C "$src" pull --quiet origin "$2"
  date +%s%N >>"$src/app.txt"
  echo "$RANDOM" >>"$src/app.txt"
  git -C "$src" commit --quiet -am "A change on $2"
  git -C "$src" push --quiet origin "$2"
}

# The app's image.yml on a push: the shared build. With a commit: the run of that push, started
# again later (Actions › Re-run all jobs). It checks out the commit it was started for.
build() { # app branch [commit]
  local dir=$work/runner/build/$1
  rm -rf "$work/runner/build"
  mkdir -p "$work/runner/build"
  git clone --quiet --branch "$2" "$GIT_BASE/$1.git" "$dir"
  if [[ -n ${3:-} ]]; then
    git -C "$dir" checkout --quiet "$3"
  fi
  GITHUB_REPOSITORY=rehearsal/$1 BRANCH=$2 step "$scripts/build.sh" "$dir"
}

build_three() { # branch
  local app all=0
  for app in "${APPS[@]}"; do
    build "$app" "$1"
    if [[ $status != 0 ]]; then
      all=$status
    fi
  done
  status=$all
}

# Nightly e2e: every line, pin and report. <outcome> is what the test step ends with for three
# that get tested (success or failure).
nightly() {
  local outcome=$1 line lines set all=0 everything=''
  checkout_pipeline
  step "$scripts/nightly-e2e.sh" lines
  lines=$(jq -r '.[]' <<<"$said")
  for line in $lines; do
    step "$scripts/nightly-e2e.sh" pin "$line"
    everything="$everything$said"$'\n'
    if [[ $status != 0 ]]; then
      all=$status
      continue
    fi
    set=$(sed -n 's/^set=//p' "$work/output")
    if [[ $(sed -n 's/^test=//p' "$work/output") == true ]]; then
      step "$scripts/nightly-e2e.sh" report "$line" "$set" "$outcome"
    else
      step "$scripts/nightly-e2e.sh" report "$line" "$set" known
    fi
    everything="$everything$said"$'\n'
    if [[ $status != 0 ]]; then
      all=$status
    fi
  done
  status=$all
  said=$everything
}

# A release button: release latest|stable, with LINE, DRY_RUN, VERSION, … in the environment.
release() {
  checkout_pipeline
  step "$scripts/release.sh" line
  if [[ $status != 0 ]]; then
    return
  fi
  checkout_three "${LINE:?}"
  step "$scripts/release.sh" target
  step "$scripts/release.sh" "$1"
}

# The New release line button, with VERSION and DRY_RUN in the environment.
new_line() {
  checkout_three development
  step "$scripts/new-release-line.sh"
}

# The Release dev images button, with NAME and the three *_BRANCH in the environment.
dev_images() {
  local app commit
  step "$scripts/dev-images.sh" check
  if [[ $status != 0 ]]; then
    return
  fi
  rm -rf "$REPOS"
  mkdir -p "$REPOS"
  for app in "${APPS[@]}"; do
    commit=$(sed -n "s/^$(short "$app")=//p" "$work/output")
    git clone --quiet "$GIT_BASE/$app.git" "$REPOS/$app"
    git -C "$REPOS/$app" checkout --quiet "$commit"
  done
  step "$scripts/dev-images.sh" build
  if [[ $status != 0 ]]; then
    return
  fi
  step "$scripts/dev-images.sh" push
}

# =====================================================================================

title "The stage: a registry on $registry, local repos in $work"

git init --quiet --bare --initial-branch main "$GIT_BASE/seb-server-pipeline.git"
for app in "${APPS[@]}"; do
  make_repo "$app"
done
# Docker Hub as it is today: v3.0.2 released the old way, with v3.0-latest and v3.0-stable on it.
for app in "${APPS[@]}"; do
  git -C "$work/src/$app" checkout --quiet v3.0.2
  docker buildx build --quiet --provenance=false --sbom=false --push \
    --tag "$(public_image "$app"):v3.0.2" "$work/src/$app" >/dev/null 2>&1
  for name in v3.0-latest v3.0-stable; do
    docker buildx imagetools create --prefer-index=false --tag "$(public_image "$app"):$name" \
      "$(public_image "$app"):v3.0.2" >/dev/null 2>&1
  done
  git -C "$work/src/$app" checkout --quiet dev-3.0
  # dev-3.0 and development have moved on since v3.0.2.
  change "$app" dev-3.0
  change "$app" development
done
old=$(three_hub v3.0.2)
isnt "the three public images have v3.0.2, v3.0-latest and v3.0-stable" "$old" "  "

# -------------------------------------------------------------------------------------
title "1. Three builds"

build_three development
worked "the shared build builds and pushes the three on development"
build_three dev-3.0
worked "… and on dev-3.0"
for app in "${APPS[@]}"; do
  image="$(internal_image "$app")@$(ghcr "$app" dev-3.0)"
  is "$app:dev-3.0 records the commit it was built from" \
    "$(label "$image" org.opencontainers.image.revision)" "$(tip "$app" dev-3.0)"
done
commit=$(tip "$server" dev-3.0)
is "seb-server got its version as <branch>-<sha>" \
  "$(label "$(internal_image "$server"):dev-3.0" rehearsal.version)" "dev-3.0-${commit:0:7}"
# A plain image is one manifest: the OCI type, or Docker's own where the docker daemon still has
# its classic image store. An index (…image.index…, …manifest.list…) would be the other thing.
kind=$(docker buildx imagetools inspect "$(internal_image "$gui"):dev-3.0" --format '{{.Manifest.MediaType}}')
case $kind in
  application/vnd.oci.image.manifest.v1+json | application/vnd.docker.distribution.manifest.v2+json) kind="$kind: plain" ;;
esac
is "the image is a plain one, not an index" "${kind##*: }" "plain"

# Only the newest commit of a branch gets the branch's name.
older=$(tip "$gui" development)
change "$gui" development
build "$gui" development
newest=$(ghcr "$gui" development)
build "$gui" development "$older"
says "the run of an older commit, started again, builds nothing" "Not built"
is "… and development stays on the newest build" "$(ghcr "$gui" development)" "$newest"
build "$gui" development
worked "the run of the newest commit can be started again"
is "… and development is still the newest commit" \
  "$(label "$(internal_image "$gui"):development" org.opencontainers.image.revision)" "$(tip "$gui" development)"

# -------------------------------------------------------------------------------------
title "2. A green night moves all three, a red one none"

LINE=dev-3.0 DRY_RUN=true release latest
refused "before the first green night there's nothing to release" "the nightly e2e hasn't passed"

nightly success
worked "night 1, green on both lines"
show "tested"
a=$(three dev-3.0)
is "the three dev-3.0-tested are the three that ran" "$(three dev-3.0-tested)" "$a"
is "the three development-tested are the three that ran" "$(three development-tested)" "$(three development)"

# Two of the three change; sps stays as it is.
change "$gui" dev-3.0
change "$server" dev-3.0
build "$gui" dev-3.0
build "$server" dev-3.0
b=$(three dev-3.0)
isnt "two new builds on dev-3.0: another three" "$b" "$a"

nightly failure
worked "night 2, red on dev-3.0 (development: the same three, not tested again)"
show "skipped"
show "failed"
is "no dev-3.0-tested moved" "$(three dev-3.0-tested)" "$a"

nightly success
worked "night 3, nothing new: the red three aren't tested again"
is "… and still no dev-3.0-tested moved" "$(three dev-3.0-tested)" "$a"

# -------------------------------------------------------------------------------------
title "3. Release latest gives the three one version"

LINE=dev-3.0 DRY_RUN=true release latest
refused "refuses while the servers' old tag workflows aren't disabled" "The git tags would start"
for app in "$server" "$sps"; do
  mkdir -p "$REHEARSAL_STATE/workflows/$app"
done
echo disabled_manually >"$REHEARSAL_STATE/workflows/$server/buildReporting.yml"
echo disabled_manually >"$REHEARSAL_STATE/workflows/$sps/build.yml"

LINE=dev-3.0 DRY_RUN=true release latest
worked "dry run (the default)"
show "version:"
none "the dry run changed nothing: no git tag" "$(three_tags v3.0.3 | tr -d ' ')"
none "… and no image" "$(three_hub v3.0.3 | tr -d ' ')"

LINE=dev-3.0 DRY_RUN=false release latest
worked "Release latest"
show "Released"
is "the three public images have v3.0.3, and it's what was tested" "$(three_hub v3.0.3)" "$a"
is "v3.0-latest moved to it on all three" "$(three_hub v3.0-latest)" "$a"
is "v3.0-stable stayed on v3.0.2" "$(three_hub v3.0-stable)" "$old"
for app in "${APPS[@]}"; do
  image="$(internal_image "$app")@$(ghcr "$app" dev-3.0-tested)"
  is "$app: the git tag v3.0.3 is on the commit of the tested image" \
    "$(tag "$app" v3.0.3)" "$(label "$image" org.opencontainers.image.revision)"
done

LINE=dev-3.0 DRY_RUN=false release latest
worked "Release latest again"
show "Nothing to do"
says "… changes nothing" "Nothing to do"

# -------------------------------------------------------------------------------------
title "4. Release stable reuses it"

LINE=dev-3.0 DRY_RUN=false release stable
worked "Release stable, the same three still tested"
show "version:"
is "v3.0-stable moved to v3.0.3 on all three" "$(three_hub v3.0-stable)" "$a"
is "the git tag v3.0-stable is on the same commits as v3.0.3" "$(three_tags v3.0-stable)" "$(three_tags v3.0.3)"
none "no v3.0.4 was made: no git tag" "$(three_tags v3.0.4 | tr -d ' ')"
none "… and no image" "$(three_hub v3.0.4 | tr -d ' ')"

# -------------------------------------------------------------------------------------
title "5. Three newer ones get the next number"

RETEST=true nightly success
worked "a night with the retest checkbox: the red three are tested again, green"
is "the three dev-3.0-tested moved to them" "$(three dev-3.0-tested)" "$b"

LINE=dev-3.0 DRY_RUN=false release stable
worked "Release stable"
show "version:"
is "the three public images have v3.0.4" "$(three_hub v3.0.4)" "$b"
is "v3.0-stable and v3.0-latest are v3.0.4" "$(three_hub v3.0-stable) $(three_hub v3.0-latest)" "$b $b"
is "v3.0.3 is still what it was" "$(three_hub v3.0.3)" "$a"
is "sps didn't change, and has both versions: the same image" "$(hub "$sps" v3.0.4)" "$(hub "$sps" v3.0.3)"
is "… and both git tags on the same commit" "$(tag "$sps" v3.0.4)" "$(tag "$sps" v3.0.3)"
isnt "the GUI changed: v3.0.4 is another commit" "$(tag "$gui" v3.0.4)" "$(tag "$gui" v3.0.3)"

# -------------------------------------------------------------------------------------
title "6. A run that stopped halfway can be run again"

for app in "${APPS[@]}"; do
  change "$app" dev-3.0
done
build_three dev-3.0
c=$(three dev-3.0)

# The nightly stops after the first of the three names.
echo "--tag $(internal_image "$server"):dev-3.0-tested " >"$REHEARSAL_STATE/break-docker"
nightly success
refused "the nightly goes green, then stops while moving the names" "Copying to"
is "the GUI's dev-3.0-tested moved" "$(ghcr "$gui" dev-3.0-tested)" "$(ghcr "$gui" dev-3.0)"
isnt "seb-server's didn't: the three tested are a mix now" "$(ghcr "$server" dev-3.0-tested)" "$(ghcr "$server" dev-3.0)"
LINE=dev-3.0 DRY_RUN=true release latest
refused "the release refuses the mix" "never went green together"
nightly success
worked "the nightly again: nothing is tested twice, the move is finished"
is "all three dev-3.0-tested are the three that went green" "$(three dev-3.0-tested)" "$c"

# The release stops after the first repo's git tag.
touch "$REHEARSAL_STATE/refuse-push-$server"
LINE=dev-3.0 DRY_RUN=false release latest
refused "Release latest stops: seb-server refuses the git tag" "Pushing the git tags to $server failed"
isnt "the GUI has its git tag v3.0.5 already" "$(tag "$gui" v3.0.5)" ""
none "seb-server has none" "$(tag "$server" v3.0.5)"
none "no image is published yet" "$(three_hub v3.0.5 | tr -d ' ')"
# … and stops again later, between the images.
echo "--tag $(public_image "$sps"):v3.0.5 " >"$REHEARSAL_STATE/break-docker"
LINE=dev-3.0 DRY_RUN=false release latest
refused "Release latest again: continues with v3.0.5, stops at the third image" "Copying to"
is "two images are published" "$(hub "$gui" v3.0.5) $(hub "$server" v3.0.5)" "$(ghcr "$gui" dev-3.0-tested) $(ghcr "$server" dev-3.0-tested)"
none "the third isn't" "$(hub "$sps" v3.0.5)"
is "v3.0-latest hasn't moved: still v3.0.4" "$(three_hub v3.0-latest)" "$b"
LINE=dev-3.0 DRY_RUN=false release latest
worked "Release latest a third time finishes it"
show "version:"
is "the three public images have v3.0.5" "$(three_hub v3.0.5)" "$c"
is "v3.0-latest is v3.0.5 on all three" "$(three_hub v3.0-latest)" "$c"
none "no v3.0.6 was made on the way" "$(three_tags v3.0.6 | tr -d ' ')$(three_hub v3.0.6 | tr -d ' ')"
LINE=dev-3.0 DRY_RUN=false release latest
says "a fourth time changes nothing" "Nothing to do"

# -------------------------------------------------------------------------------------
title "7. A version is never overwritten"

LINE=dev-3.0 DRY_RUN=false VERSION=v3.0.9 release stable
refused "three that have a version can't get a second one" "are v3.0.5 already"

change "$gui" dev-3.0
build "$gui" dev-3.0
nightly success
d=$(three dev-3.0-tested)
isnt "a new build, a green night: three without a version" "$d" "$c"

LINE=dev-3.0 DRY_RUN=false VERSION=v3.0.2 release stable
refused "a version released the old way is taken" "v3.0.2 is taken already"
LINE=dev-3.0 DRY_RUN=false VERSION=v3.0.5 release stable
refused "a version of other three is taken" "v3.0.5 is taken already"
# Somebody pushed an image as v3.0.6 by hand, without a git tag.
docker buildx imagetools create --prefer-index=false --tag "$(public_image "$server"):v3.0.6" \
  "$(public_image "$server"):v3.0.2" >/dev/null 2>&1
LINE=dev-3.0 DRY_RUN=false VERSION=v3.0.6 release stable
refused "a version that's on Docker Hub as another image is refused" "exists already and is another image"
# Somebody tagged v3.0.8 by hand in one repo, on another commit.
git -C "$GIT_BASE/$sps.git" tag v3.0.8 "$(tag "$sps" v3.0.0)"
LINE=dev-3.0 DRY_RUN=false VERSION=v3.0.8 release stable
refused "a version with a git tag in one of the repos is taken" "v3.0.8 is taken already"

LINE=dev-3.0 DRY_RUN=false release latest
worked "Release latest takes the next number that's free everywhere"
show "version:"
is "… which is v3.0.9" "$(three_hub v3.0.9)" "$d"
is "v3.0.6 is still the image pushed by hand" "$(hub "$server" v3.0.6)" "$(hub "$server" v3.0.2)"
is "v3.0.2 to v3.0.5 are what they were" \
  "$(three_hub v3.0.2) $(three_hub v3.0.3) $(three_hub v3.0.4) $(three_hub v3.0.5)" "$old $a $b $c"

# -------------------------------------------------------------------------------------
title "8. New release line"

VERSION=3.1 DRY_RUN=true new_line
worked "dry run (the default)"
show "dev-3.1"
none "the dry run created nothing" "$(tip "$gui" dev-3.1)$(tip "$server" dev-3.1)$(tip "$sps" dev-3.1)"
VERSION=3.0 DRY_RUN=false new_line
refused "a line that exists is refused" "exists already in all three"
VERSION=2.9 DRY_RUN=false new_line
refused "a line older than the newest is refused" "newer than dev-2.9"
VERSION=dev-3.1 DRY_RUN=false new_line
refused "only a number is taken" "has to look like 3.2"

touch "$REHEARSAL_STATE/refuse-push-$sps"
VERSION=3.1 DRY_RUN=false new_line
refused "the button stops: sps refuses the new branch" "Creating dev-3.1 in $sps failed"
is "the GUI has dev-3.1" "$(tip "$gui" dev-3.1)" "$(tip "$gui" development)"
is "seb-server has it too" "$(tip "$server" dev-3.1)" "$(tip "$server" development)"
none "sps hasn't" "$(tip "$sps" dev-3.1)"
checkout_pipeline
step "$scripts/nightly-e2e.sh" lines
is "the current line is still dev-3.0, as long as one repo is missing" "$said" '["development","dev-3.0"]'
VERSION=3.1 DRY_RUN=false new_line
worked "the button again finishes it"
show "exists in"
for app in "${APPS[@]}"; do
  is "$app: dev-3.1 is at the head of development" "$(tip "$app" dev-3.1)" "$(tip "$app" development)"
done
VERSION=3.1 DRY_RUN=false new_line
refused "and once more is refused" "exists already in all three"

step "$scripts/nightly-e2e.sh" lines
is "the nightly's lines are development and dev-3.1 now" "$said" '["development","dev-3.1"]'
LINE=dev-3.0 DRY_RUN=true release latest
refused "dev-3.0 isn't released any more" "isn't the current release line"

build_three dev-3.1
nightly success
LINE=dev-3.1 DRY_RUN=false release latest
worked "the new line's first release"
show "version:"
is "… is v3.1.0, on all three" "$(three_hub v3.1.0)" "$(three dev-3.1-tested)"

# -------------------------------------------------------------------------------------
title "9. Release dev images"

for name in v3.1.1 v3.1-latest latest development dev-3.1 dev-3.1-tested; do
  NAME=$name dev_images
  refused "the name $name is refused" "is a name of the release pipeline"
done
GUI_BRANCH=nope dev_images
refused "a branch that doesn't exist is refused" "has no branch 'nope'"

dev_images
worked "the defaults: development of all three, as dev-testing"
for app in "${APPS[@]}"; do
  is "$app:dev-testing is built from development" \
    "$(label "$(public_image "$app"):dev-testing" org.opencontainers.image.revision)" "$(tip "$app" development)"
done
commit=$(tip "$sps" development)
is "sps got its version as <branch>-<sha>" \
  "$(label "$(public_image "$sps"):dev-testing" rehearsal.version)" "development-${commit:0:7}"

# One branch per repo, and a name of its own.
git -C "$work/src/$gui" checkout --quiet -b feature/new-page development
change_branch=feature/new-page
date +%s >>"$work/src/$gui/app.txt"
git -C "$work/src/$gui" commit --quiet -am "A feature"
git -C "$work/src/$gui" push --quiet origin "$change_branch"
NAME=dev-new-page GUI_BRANCH=$change_branch SERVER_BRANCH=dev-3.1 dev_images
worked "a branch per repo, as dev-new-page"
is "the GUI's is the feature branch" \
  "$(label "$(public_image "$gui"):dev-new-page" org.opencontainers.image.revision)" "$(tip "$gui" "$change_branch")"
is "seb-server's is dev-3.1" \
  "$(label "$(public_image "$server"):dev-new-page" org.opencontainers.image.revision)" "$(tip "$server" dev-3.1)"
isnt "dev-testing is still there next to it" "$(hub "$gui" dev-testing)" "$(hub "$gui" dev-new-page)"

# One of the three doesn't build: none is published.
git -C "$work/src/$sps" checkout --quiet -b broken development
echo "COPY nothing-here /x" >>"$work/src/$sps/Dockerfile"
git -C "$work/src/$sps" commit --quiet -am "Break the build"
git -C "$work/src/$sps" push --quiet origin broken
NAME=dev-broken SPS_BRANCH=broken dev_images
isnt "a branch that doesn't build stops the button" "$status" 0
none "and none of the three is published under that name" "$(three_hub dev-broken | tr -d ' ')"

# -------------------------------------------------------------------------------------
title "10. Rehearsal mode (PUBLIC_NAMESPACE): another account, git tags with rehearsal/"

export PUBLIC_NAMESPACE=$registry/trial
real=$(three_tags v3.1.0)
LINE=dev-3.1 DRY_RUN=false release latest
worked "Release latest as a rehearsal"
show "Rehearsal"
show "version:"
is "the versions continue from the real ones: v3.1.1, in the rehearsal account" "$(three_hub v3.1.1)" "$(three dev-3.1-tested)"
isnt "the git tags are rehearsal/v3.1.1" "$(three_tags rehearsal/v3.1.1 | tr -d ' ')" ""
none "there's no real git tag v3.1.1" "$(three_tags v3.1.1 | tr -d ' ')"
is "the real git tag v3.1.0 is where it was" "$(three_tags v3.1.0)" "$real"
LINE=dev-3.1 DRY_RUN=false release stable
worked "Release stable as a rehearsal reuses v3.1.1"
isnt "… with the git tag rehearsal/v3.1-stable" "$(three_tags rehearsal/v3.1-stable | tr -d ' ')" ""
unset PUBLIC_NAMESPACE
none "the official images have no v3.1.1" "$(three_hub v3.1.1 | tr -d ' ')"
none "… and no v3.1-stable" "$(three_hub v3.1-stable | tr -d ' ')"
LINE=dev-3.1 DRY_RUN=true release latest
says "back without PUBLIC_NAMESPACE, the rehearsal's version doesn't count: still v3.1.0" \
  "**v3.1.0**, which these three have from an earlier release"

# -------------------------------------------------------------------------------------
title "The notes (branch data of this repo)"
git -C "$GIT_BASE/seb-server-pipeline.git" ls-tree -r --name-only data | sed 's/^/    /'

echo
echo "$passed checks passed, $wrong wrong."
if ((wrong > 0)); then
  exit 1
fi
