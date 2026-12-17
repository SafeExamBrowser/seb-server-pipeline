#!/usr/bin/env bash
# Applies the rulesets in rulesets/ to the three repos, and those in rulesets/pipeline/ to this
# one. GitHub never reads that folder: this script is what makes a change there real. Run it by
# hand, as somebody who may administer the repos. See rulesets/README.md.
#
#   apply-rulesets.sh [--apply] [<repo> …]
#       Without --apply (the default) nothing changes: it reads the rulesets the repos have now
#       and shows, per file, whether it's the same, what differs, or that it's new. With --apply
#       it updates the rulesets that have the file's name and creates the ones that are missing.
#       A ruleset on GitHub that has no file here is reported and left alone.
#       <repo> limits it to some of the four, e.g. seb-server.
#
# Env:
#   OWNER           the organisation (default: this repo's owner on GitHub, else SafeExamBrowser)
#   RELEASE_APP_ID  the release App's id, if it isn't the one written in the files. It's the
#                   only bypass in tags.json, new-release-lines.json and pipeline/data.json.
# Needs gh, logged in, and jq.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/.." && pwd)
# shellcheck source-path=SCRIPTDIR source=images.sh
. "$here/images.sh"

apply=false
only=()
for arg in "$@"; do
  case $arg in
    --apply) apply=true ;;
    -*)
      echo "Usage: $0 [--apply] [<repo> …]" >&2
      exit 2
      ;;
    *) only+=("$arg") ;;
  esac
done

# This repo's name and owner on GitHub, from its origin; before it has one, the folder's name.
origin=$(git -C "$root" remote get-url origin 2>/dev/null || true)
origin=${origin%.git}
pipeline=$(basename "${origin:-$root}")
owner=${OWNER:-}
if [[ -z $owner && $origin =~ [:/]([^/:]+)/[^/]+$ ]]; then
  owner=${BASH_REMATCH[1]}
fi
owner=${owner:-SafeExamBrowser}

# The only call that changes anything. Refuses unless --apply was given.
write() {
  if ! $apply; then
    echo "apply-rulesets.sh: tried to write without --apply." >&2
    exit 1
  fi
  gh api --method "$1" "$2" --input - >/dev/null
}

# A ruleset the way the files have it: only what a file sets, keys sorted.
normal() {
  jq -S '{name, target, enforcement, bypass_actors: [.bypass_actors[]? | {actor_id, actor_type, bypass_mode}],
    conditions, rules: [.rules[] | if .parameters then {type, parameters} else {type} end]}'
}

# The file as it's sent: with the release App's id, if another one was given.
wanted() {
  if [[ -n ${RELEASE_APP_ID:-} ]]; then
    jq --argjson id "$RELEASE_APP_ID" '(.bypass_actors[] | select(.actor_type == "Integration") | .actor_id) = $id' "$1"
  else
    cat "$1"
  fi
}

changes=0

# apply_to <repo> <file> …
apply_to() {
  local repo=$1 file name id live list names
  shift
  echo
  echo "## $owner/$repo"
  if ! list=$(gh api --paginate "repos/$owner/$repo/rulesets?includes_parents=false" 2>&1); then
    echo "- can't read its rulesets (does the repo exist yet?): $(tail -1 <<<"$list")"
    changes=$((changes + 1))
    return
  fi
  names=''
  for file in "$@"; do
    name=$(jq -r .name "$file")
    names="$names$name"$'\n'
    id=$(jq -r --arg name "$name" '.[] | select(.name == $name and .source_type == "Repository") | .id' <<<"$list" | head -1)
    if [[ -z $id ]]; then
      changes=$((changes + 1))
      if $apply; then
        wanted "$file" | write POST "repos/$owner/$repo/rulesets"
        echo "- $name: created"
      else
        echo "- $name: new (would be created)"
      fi
      continue
    fi
    live=$(gh api "repos/$owner/$repo/rulesets/$id" | normal)
    if [[ $live == "$(wanted "$file" | normal)" ]]; then
      echo "- $name: the same"
      continue
    fi
    changes=$((changes + 1))
    if $apply; then
      wanted "$file" | write PUT "repos/$owner/$repo/rulesets/$id"
      echo "- $name: updated"
    else
      echo "- $name: differs (would be updated). Now on GitHub (-) and in the file (+):"
      diff <(echo "$live") <(wanted "$file" | normal) | grep '^[<>]' | sed 's/^</    -/; s/^>/    +/' || true
    fi
  done
  jq -r '.[] | select(.source_type == "Repository") | .name' <<<"$list" | while read -r name; do
    if ! grep -qxF "$name" <<<"$names"; then
      echo "- $name: on GitHub, but no file here. Left alone."
    fi
  done
}

wants() {
  local repo
  if ((${#only[@]} == 0)); then
    return 0
  fi
  for repo in "${only[@]}"; do
    if [[ $repo == "$1" ]]; then
      return 0
    fi
  done
  return 1
}

if $apply; then
  echo "# Applying the rulesets"
else
  echo "# Dry run: nothing changes. Run it with --apply to change the rulesets."
fi
app=${RELEASE_APP_ID:-$(jq -r '.bypass_actors[0].actor_id' "$root/rulesets/tags.json")}
slug=$(gh api "orgs/$owner/installations" --jq ".installations[] | select(.app_id == $app) | .app_slug" 2>/dev/null || true)
echo "The release App: id $app (${slug:-not installed in $owner, or not visible to you})."

for repo in "${APPS[@]}"; do
  if wants "$repo"; then
    apply_to "$repo" "$root"/rulesets/*.json
  fi
done
if wants "$pipeline"; then
  apply_to "$pipeline" "$root"/rulesets/pipeline/*.json
fi

echo
if $apply; then
  echo "Done: $changes ruleset(s) created or updated."
elif ((changes == 0)); then
  echo "Nothing to do: the rulesets on GitHub are what the files say."
else
  echo "$changes ruleset(s) would be created or updated. Nothing changed."
fi
