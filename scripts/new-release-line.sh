#!/usr/bin/env bash
# The "New release line" button (new-release-line.yml): creates dev-x.y at the head of development
# in each of the three repos, as the release App. By hand that's refused (ruleset
# rulesets/new-release-lines.json). See README.md.
#
# The new line becomes the current one as soon as all three repos have it: from then on the
# nightly e2e and the release buttons leave the line before it alone.
#
#   1. Checks all three: the number is newer than every dev-x.y there is, and dev-x.y doesn't
#      exist anywhere. A dev-x.y that exists in one or two of the repos and has no commit of its
#      own yet is what a run that stopped halfway left behind: the run continues with the rest.
#   2. Creates the branch in each repo that doesn't have it. Pushed as the release App, so the
#      new branch starts the image build there.
#
# Env:
#   VERSION   the new line's number, e.g. 3.2 for dev-3.2
#   DRY_RUN   true (default) only shows what would happen; false creates the branches
#   REPOS     where the three repos are checked out (default: repos), as repos/<repo>, on
#             development with its history and the release App's credentials
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source-path=SCRIPTDIR source=common.sh
. "$here/common.sh"

repos=${REPOS:-repos}

create() {
  local dry number line i app heads newest existing=0 at=() has=() tips=()
  number=${VERSION:-}
  number=${number//[[:space:]]/}
  if [[ ! $number =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    fail "The number has to look like 3.2 (for dev-3.2), not '$number'."
  fi
  line=dev-$number
  dry=${DRY_RUN:-true}
  if [[ $dry != true && $dry != false ]]; then
    fail "DRY_RUN is true or false, not '$dry'."
  fi

  # 1. Check all three before anything changes.
  for i in 0 1 2; do
    app=${APPS[$i]}
    heads=$(git -C "$repos/$app" ls-remote --heads origin)
    at[i]=$(awk '$2 == "refs/heads/development" { print $1 }' <<<"$heads")
    if [[ -z ${at[$i]} ]]; then
      fail "$app has no branch development."
    fi
    newest=$(awk -F refs/heads/ '{ print $2 }' <<<"$heads" | grep -E '^dev-[0-9]+\.[0-9]+$' |
      grep -vx "$line" | sort -V | tail -1) || true
    if [[ -n $newest && $(printf '%s\n' "$newest" "$line" | sort -V | tail -1) != "$line" ]]; then
      fail "$app has $newest already, which is newer than $line. A new line is always the newest."
    fi
    has[i]=false
    tips[i]=$(awk -v ref="refs/heads/$line" '$2 == ref { print $1 }' <<<"$heads")
    if [[ -n ${tips[$i]} ]]; then
      has[i]=true
      existing=$((existing + 1))
    fi
  done
  if ((existing == 3)); then
    fail "$line exists already in all three repos."
  fi
  for i in 0 1 2; do
    app=${APPS[$i]}
    if ${has[$i]}; then
      # Its own commits mean somebody works on it already: then it isn't ours to complete.
      git -C "$repos/$app" fetch --quiet --no-tags origin "refs/heads/$line"
      if ! git -C "$repos/$app" merge-base --is-ancestor "${tips[$i]}" "${at[$i]}"; then
        fail "$app has $line already, with commits development doesn't have, and the other" \
          "repos don't have it. That isn't what a run that stopped leaves behind: nothing created."
      fi
    fi
  done

  # The plan.
  if [[ $dry == true ]]; then
    say "### Dry run: New release line $line (nothing changes)"
  else
    say "### New release line $line"
  fi
  say
  if ((existing > 0)); then
    say "$line exists in $existing of the three repos already, as an earlier run left it." \
      "This run continues with the rest."
    say
  fi
  for i in 0 1 2; do
    if ${has[$i]}; then
      say "- ${APPS[$i]}: $line is there already"
    else
      say "- ${APPS[$i]}: $line new, at \`${at[$i]}\` (development)"
    fi
  done
  if [[ $dry == true ]]; then
    say
    say "Dry run: nothing changed. Run it again without dry run to create the line."
    return
  fi

  # 2. Create it. A branch can't be taken back (the release-lines ruleset forbids deleting it),
  # so if one push fails the run stops, and running it again continues.
  for i in 0 1 2; do
    app=${APPS[$i]}
    if ${has[$i]}; then
      continue
    fi
    if ! git -C "$repos/$app" push origin "${at[$i]}:refs/heads/$line"; then
      fail "Creating $line in $app failed. Run the button again: it continues with the repos" \
        "that don't have it yet."
    fi
  done

  say
  say "Created. $line is the current release line now: the nightly e2e tests development and" \
    "$line, and the release buttons only take $line. Its first images are being built."
}

create
