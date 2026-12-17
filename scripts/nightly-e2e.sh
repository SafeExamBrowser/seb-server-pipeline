#!/usr/bin/env bash
# The nightly e2e, per line (development and the current release line). Tests the three images of
# a line together and, only if green, moves the three <line>-tested names to them. Called by
# nightly-e2e.yml, which checks out the tested GUI commit, installs it and uploads the report in
# between. See README.md.
#
#   nightly-e2e.sh lines
#       The lines to test, as JSON: development, then the current release line (the newest dev-x.y
#       that all three repos have).
#   nightly-e2e.sh pin <line>
#       1. Pins the three images of the line by digest and reads the commits they were built from,
#          so a push during the run can't change what's tested. 2. Says to skip if exactly these
#          three already have a result (a red one not with RETEST=true, the retest checkbox).
#          Writes set (the three, as JSON), gui_image (name@digest), gui_revision and test
#          (true/false) to $GITHUB_OUTPUT.
#   nightly-e2e.sh test <set> <client dir>
#       3. Tests exactly those three, with the e2e tests in <client dir> (the tested GUI commit's
#          client/).
#   nightly-e2e.sh report <line> <set> <outcome>
#       4. Notes the result for these three. 5. Puts the three <line>-tested names on the newest
#          three that went green together: after a green run that's what ran, after a red one
#          nothing moves. <outcome> is the test step's (success, failure), or known if pin said
#          to skip; anything else means it couldn't test, and the three are tested again next run.
#
# Results are remembered per three, not per commit: a commit can be green with one partner and
# red with the next. The note "these three went green" is written before the names move, because
# moving three names can stop halfway: the release buttons refuse three without that note, and the
# next run finishes the move.
#
# The repo variable E2E_MODE picks how step 3 tests:
#   image (default)  runs the GUI image inside the runner and the mocked suite against it. The
#                    servers' images are pinned and promoted with it, but nothing starts them yet.
#   server           runs the three on the e2e server and the full suite against them
#                    (e2e-on-server.sh, a placeholder until the server is linked).
#
# Needs GITHUB_REPOSITORY_OWNER, docker logged in to ghcr (packages: write), APP_SLUG and GH_TOKEN
# (to look the App's user up), and this repo checked out with the release App's credentials (for
# the notes).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source-path=SCRIPTDIR source=common.sh
. "$here/common.sh"

case ${E2E_MODE:-image} in
  image) suite="Mocked suite against the GUI image" ;;
  server) suite="Full suite on the e2e server" ;;
  *)
    echo "::error::Unknown E2E_MODE '$E2E_MODE': use image or server, or remove the variable." >&2
    exit 1
    ;;
esac

lines() {
  local current
  current=$(current_line)
  {
    echo development
    echo "$current"
  } | jq -R -s -c 'split("\n") | map(select(. != ""))'
}

pin() {
  local line=$1 i note result='' test=true
  pin_three "$line" "has the build run on $line in that repo yet?"

  # Only a finished result counts. Three that couldn't be tested (set up failed, cancelled) have
  # no note and are tested again, red ones too with RETEST=true. Green ones never are: if they
  # turned red, the <line>-tested names would point at three that failed.
  data_fetch
  note=$(data_read "nightly/$line/$(set_key).json")
  if [[ -n $note ]] && same_three <<<"$note"; then
    result=$(jq -r .result <<<"$note")
  fi
  if [[ $result == green || ($result == red && ${RETEST:-} != true) ]]; then
    test=false
  fi

  {
    echo "set=$(set_json)"
    echo "gui_image=$(internal_image "${APPS[0]}")@${digests[0]}"
    echo "gui_revision=${revisions[0]}"
    echo "test=$test"
  } >>"$GITHUB_OUTPUT"
  {
    echo "### $line"
    echo
    for i in 0 1 2; do
      echo "- ${APPS[$i]}: \`$(internal_image "${APPS[$i]}")@${digests[$i]}\`, commit \`${revisions[$i]}\`"
    done
    if [[ $test == false ]]; then
      echo "- skipped: these three already have a result ($result)"
    fi
  } >>"$summary"
  if [[ $test == false ]]; then
    echo "Skipped: these three already have a result ($result)."
  fi
}

run_tests() {
  local set=$1 client=$2 image
  if [[ ${E2E_MODE:-image} == server ]]; then
    "$here/e2e-on-server.sh" "$set"
    return
  fi
  load_set "$set"
  image="$(internal_image "${APPS[0]}")@${digests[0]}"

  # The mocked suite answers every /api/ call in the browser, so the gateway never reaches a
  # backend. It only needs these to start. .invalid never resolves, so nothing real is called.
  docker run --detach --name nightly-e2e --publish 127.0.0.1:3001:3001 \
    --env SERVER_PORT=3001 \
    --env SEB_SERVER_URL=http://seb-server.invalid \
    --env SEB_SERVER_USERNAME=e2e --env SEB_SERVER_PASSWORD=e2e \
    --env PROCTOR_SERVER_URL=http://proctor-server.invalid \
    --env PROCTOR_SERVER_USERNAME=e2e --env PROCTOR_SERVER_PASSWORD=e2e \
    "$image" >/dev/null
  trap 'echo "::group::Gateway log"; docker logs nightly-e2e 2>&1; echo "::endgroup::"
        docker rm --force nightly-e2e >/dev/null' EXIT

  local i
  for i in $(seq 30); do
    if curl --silent --fail --output /dev/null http://localhost:3001/; then
      break
    fi
    if [[ $(docker inspect --format '{{.State.Running}}' nightly-e2e) != true || $i == 30 ]]; then
      echo "::error::The image didn't start (gateway log below)." >&2
      return 1
    fi
    sleep 1
  done

  (cd "$client" && BASE_URL=http://localhost:3001/ npm run test:e2e)
}

# The note for the pinned three.
note() {
  jq -n --arg line "$1" --arg result "$2" --arg suite "$suite" --argjson images "$(set_json)" \
    --arg run "$(run_url)" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '{line: $line, result: $result, suite: $suite, images: $images, run: $run, at: $at}'
}

# Puts the three <line>-tested names on the newest three that went green together. Mostly there's
# nothing to do. It moves names after a green run, and after a run that stopped halfway through
# moving them.
promote() {
  local line=$1 path note='' i app want now
  for path in $(data_list "nightly/$line"); do
    note=$(data_read "$path")
    if [[ -n $note && $(jq -r .result <<<"$note") == green ]]; then
      break
    fi
    note=''
  done
  if [[ -z $note ]]; then
    say "- $line-tested: no three have gone green together yet"
    return
  fi
  for i in 0 1 2; do
    app=${APPS[$i]}
    want=$(jq -r --arg app "$app" '.images[$app].digest' <<<"$note")
    now=$(digest_of "$(internal_image "$app"):$line-tested")
    if [[ $now == "$want" ]]; then
      say "- $app: $line-tested stays on ${want:7:12}"
    else
      copy_image "$(internal_image "$app")@$want" "$(internal_image "$app"):$line-tested"
      say "- $app: $line-tested moved to ${want:7:12}"
    fi
  done
}

report() {
  local line=$1 outcome=$3
  load_set "$2"
  case $outcome in
    success)
      # The note first: the release buttons only take three that have it, so names that stopped
      # moving halfway can't be released as a mix.
      as_release_app
      note "$line" green | data_write "nightly/$line/$(set_key).json" "$line: green $(set_key)" ||
        fail "$suite passed, but the note couldn't be written, so no name moved. Tested again next run."
      say "- $suite passed: these three went green together."
      promote "$line"
      ;;
    failure)
      as_release_app
      note "$line" red | data_write "nightly/$line/$(set_key).json" "$line: red $(set_key)" ||
        fail "$suite failed, and the note couldn't be written. Tested again next run."
      say "- $suite failed: no name moves to these three."
      promote "$line"
      ;;
    known)
      promote "$line"
      ;;
    *)
      # Set up failed or cancelled: no result, so the next run tests these three again.
      say "- not tested: set up failed or the run was cancelled. Tested again next run."
      ;;
  esac
}

case ${1:-} in
  lines) lines ;;
  pin) pin "$2" ;;
  test) run_tests "$2" "$3" ;;
  report) report "$2" "$3" "$4" ;;
  *)
    echo "Usage: $0 lines | pin <line> | test <set> <client dir> | report <line> <set> <outcome>" >&2
    exit 2
    ;;
esac
