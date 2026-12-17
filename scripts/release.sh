#!/usr/bin/env bash
# The release buttons (release-latest.yml, release-stable.yml). Publishes the three images the
# nightly e2e passed together on a release line (the three <line>-tested) under one version, and
# tags the three commits they were built from. Never builds anything. See README.md.
#
#   release.sh line
#       Checks that $LINE is the current release line, before anything is checked out.
#   release.sh target
#       Where the buttons publish: writes registry (host of the public images) and official (true
#       for the official images, false for a rehearsal) to $GITHUB_OUTPUT.
#   release.sh latest | stable
#       1. Pins the three <line>-tested by digest and reads the commits they were built from.
#          Refuses three that have no note "these three went green together" (nightly-e2e.sh).
#       2. Gives them one version vX.Y.Z: the one these three got from an earlier release, else
#          the next free one (stable: or the one typed). Three images never get two versions as a
#          set; an image that didn't change since the last release gets the new version too.
#       3. Checks everything in all three before anything changes.
#       4. Claims the version: a note that says which three it belongs to. From here on a second
#          run continues with the same version.
#       5. Git: an annotated tag vX.Y.Z on each of the three commits; stable also moves the tag
#          vX.Y-stable there.
#       6. Publishes the three as vX.Y.Z and moves the pointers there:
#            latest  vX.Y-latest
#            stable  vX.Y-stable and vX.Y-latest
#       Safe to run again after a failure: what's already done is skipped.
#
# Env:
#   LINE              the release line (dev-x.y), typed into the button
#   DRY_RUN           true (default) only shows what would happen; false releases
#   VERSION           stable, optional: the version to use instead of the next free one
#   GUI_COMMIT, SERVER_COMMIT, SPS_COMMIT
#                     stable, optional: the commits uat signed off; refuses if a <line>-tested is
#                     another one
#   PUBLIC_NAMESPACE  repo variable, optional: anything but the official account is a rehearsal.
#                     Its git tags get the prefix rehearsal/ and its claims go to rehearsal/, so
#                     the real ones stay untouched; its versions continue from the real ones.
#   REPOS             where the three repos are checked out (default: repos), as repos/<repo>
#   APP_SLUG          the release App's name (steps.app.outputs.app-slug): the tags' author
#   GH_TOKEN          the release App's token: reads the state of the three repos' workflows
#                     (public repos: no Actions permission needed)
# Needs docker logged in to ghcr (read) and to the public registry (write); the three repos
# checked out on the line with all tags, and this repo, all with the release App's credentials.
# The workflow's own token only reaches this repo, and may not push a tag on a commit whose
# .github/workflows/ differs from every branch tip, which a tested commit's often does.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source-path=SCRIPTDIR source=common.sh
. "$here/common.sh"

repos=${REPOS:-repos}
if [[ $(public_namespace) == "$(official_namespace)" ]]; then
  official=true
  prefix=
  claims=versions
else
  official=false
  prefix=rehearsal/
  claims=rehearsal/versions
fi

# Checks $LINE and sets line and xy (dev-3.0 and 3.0).
read_line() {
  local current
  line=${LINE:-}
  line=${line//[[:space:]]/}
  if [[ ! $line =~ ^dev-([0-9]+\.[0-9]+)$ ]]; then
    fail "The line has to be a release line like dev-3.0, not '$line'."
  fi
  xy=${BASH_REMATCH[1]}
  current=$(current_line)
  if [[ $line != "$current" ]]; then
    fail "$line isn't the current release line (that's ${current:-none yet}). Only the newest" \
      "dev-x.y that all three repos have is tested and released."
  fi
}

# The commit a git tag of an app is on, or nothing.
tag_commit() {
  git -C "$repos/$1" rev-parse --quiet --verify "refs/tags/$2^{commit}" || true
}

# The line's versions that are taken, newest first: every vX.Y.Z with a git tag in one of the
# three repos or with a claim. While rehearsing also the rehearsal's (without the prefix).
versions() {
  local app pattern="v${xy//./\\.}\\.(0|[1-9][0-9]*)"
  {
    for app in "${APPS[@]}"; do
      git -C "$repos/$app" tag -l | grep -E "^($prefix)?$pattern\$" | sed "s|^$prefix||" || true
    done
    {
      data_list versions
      data_list "$claims"
    } | sed 's|^.*/||; s|\.json$||' | grep -E "^$pattern\$" || true
  } | sort -urV
}

# The version the pinned three have from an earlier release, or nothing.
claimed() {
  local path claim
  for path in $(data_list "$claims"); do
    claim=$(data_read "$path")
    if [[ -n $claim ]] && same_three <<<"$claim"; then
      jq -r .version <<<"$claim"
      return
    fi
  done
}

# Whether one of the three public images has the name already.
on_public() {
  local app
  for app in "${APPS[@]}"; do
    if [[ -n $(digest_of "$(public_image "$app"):$1") ]]; then
      return 0
    fi
  done
  return 1
}

# What a name on an app's public image points at now: a version, or why not.
describe() {
  local now v d
  now=$(digest_of "$(public_image "$1"):$2")
  if [[ -z $now ]]; then
    echo "nothing"
    return
  fi
  for v in $(versions | head -10); do
    d=$(digest_of "$(public_image "$1"):$v")
    if [[ $d == "$now" ]]; then
      echo "$v"
      return
    fi
  done
  echo "an image without a version (${now:7:12})"
}

# Whether the workflow file on stdin starts on a tag push: on create, on push without a filter,
# or on push with a tags filter. A push with only a branches filter doesn't.
starts_on_tags() {
  awk '
    function decide() {
      if (event == "create" || (event == "push" && (tags || !branches))) yes = 1
    }
    /^on:/ {
      on = 1
      rest = $0
      sub(/^on:[ \t]*/, "", rest)
      sub(/#.*/, "", rest)
      if (rest ~ /(^|[^a-z_-])(push|create)([^a-z_-]|$)/) yes = 1
      next
    }
    !on || /^[ \t]*(#.*)?$/ { next }
    /^[^ \t]/ { exit }
    {
      match($0, /^[ \t]*/)
      if (!level) level = RLENGTH
      if (RLENGTH == level) {
        decide()
        event = $0
        sub(/^[ \t]*(- )?/, "", event)
        sub(/[ \t]*(:.*|#.*)?$/, "", event)
        tags = branches = 0
      } else if ($0 ~ /^[ \t]*tags(-ignore)?:/) {
        tags = 1
      } else if ($0 ~ /^[ \t]*branches(-ignore)?:/) {
        branches = 1
      }
    }
    END {
      decide()
      exit !yes
    }
  '
}

# A tag pushed by the release App starts every workflow of the tagged commit that listens to tag
# pushes. The servers' old workflows (buildReporting.yml, sps's build.yml) rebuild from source and
# push over the official image under the tag's name, so each of them has to be disabled (Actions ›
# the workflow › ⋯ › Disable workflow). Deleting its file isn't enough: the tagged commit still has
# it, and GitHub then calls the workflow deleted (or forgets it) and won't disable it any more.
# Such a commit can't be released.
#   check_tag_workflows <app> <commit>
check_tag_workflows() {
  local app=$1 commit=$2 f file state blocking=''
  for f in $(git -C "$repos/$app" ls-tree --name-only "$commit" .github/workflows/); do
    file=$(basename "$f")
    if git -C "$repos/$app" show "$commit:$f" | starts_on_tags; then
      state=$(gh api "repos/$(owner)/$app/actions/workflows/$file" --jq .state 2>/dev/null) ||
        state="unknown to GitHub"
      if [[ $state != disabled_manually ]]; then
        blocking="$blocking $file ($state)"
      fi
    fi
  done
  if [[ -n $blocking ]]; then
    fail "The git tags would start$blocking in $app, which can publish to $(official_image "$app")." \
      "If it's active, disable it first: Actions › the workflow › ⋯ › Disable workflow. A deleted" \
      "or unknown one can't be disabled: wait until $line-tested is a newer commit without it."
  fi
}

# Gives the pinned image of app <i> the public name <name>, unless it has it already.
publish() {
  local i=$1 name=$2 to now
  to="$(public_image "${APPS[$i]}"):$name"
  now=$(digest_of "$to")
  if [[ $now == "${digests[$i]}" ]]; then
    return
  fi
  changed=true
  copy_image "$(internal_image "${APPS[$i]}")@${digests[$i]}" "$to"
}

release() {
  local kind=$1 dry i j app repo note signed claim typed last number have at name was
  local pointers=() from=() tag_now=() stable_now=() need_tag=() need_stable=()

  read_line
  # Typed inputs, without stray spaces from copy and paste.
  typed=${VERSION:-}
  typed=${typed//[[:space:]]/}
  dry=${DRY_RUN:-true}
  if [[ $dry != true && $dry != false ]]; then
    fail "DRY_RUN is true or false, not '$dry'."
  fi
  if [[ $kind == stable ]]; then
    pointers=("v$xy-stable" "v$xy-latest")
  else
    pointers=("v$xy-latest")
  fi
  stable_tag=${prefix}v$xy-stable

  # 1. Pin the three, so the nightly moving a <line>-tested meanwhile can't change what's released.
  pin_three "$line-tested" "the nightly e2e hasn't passed on $line yet."
  for i in 0 1 2; do
    app=${APPS[$i]}
    repo=$repos/$app
    if ! git -C "$repo" merge-base --is-ancestor "${revisions[$i]}" "refs/remotes/origin/$line" 2>/dev/null; then
      fail "$app: $line-tested was built from ${revisions[$i]:0:8}, which isn't on $line."
    fi
    signed=$(input "$app" COMMIT)
    if [[ -n $signed ]]; then
      signed=$(git -C "$repo" rev-parse --quiet --verify "$signed^{commit}") ||
        fail "$app: there's no commit '$(input "$app" COMMIT)'."
      if [[ $signed != "${revisions[$i]}" ]]; then
        fail "$app: uat signed off ${signed:0:8}, but $line-tested is ${revisions[$i]:0:8} now." \
          "Have uat check ${revisions[$i]:0:8} first, or leave the commit empty."
      fi
    fi
  done
  # Moving three names can stop halfway, and then the three -tested are a mix that never ran
  # together. Only three with the nightly's note are released.
  data_fetch
  note=$(data_read "nightly/$line/$(set_key).json")
  if [[ -z $note ]] || ! same_three <<<"$note" || [[ $(jq -r .result <<<"$note") != green ]]; then
    fail "The three $line-tested images never went green together: the nightly e2e was" \
      "probably stopped while it moved the names. Run Nightly e2e again, then this button."
  fi
  at=$(jq -r .at <<<"$note")

  # 2. The version.
  claim=$(claimed)
  if [[ -n $claim ]]; then
    version=$claim
    new=false
    if [[ ! $version =~ ^v${xy//./\\.}\. ]]; then
      fail "These three are $version already, which isn't a version of $line."
    fi
    if [[ -n $typed && $typed != "$version" ]]; then
      fail "These three are $version already, so they can't become $typed too."
    fi
  elif [[ -n $typed ]]; then
    if [[ ! $typed =~ ^v${xy//./\\.}\.(0|[1-9][0-9]*)$ ]]; then
      fail "'$typed' isn't a version of $line (v$xy.<number>)."
    fi
    if grep -qx "$typed" <<<"$(versions)"; then
      fail "$typed is taken already."
    fi
    version=$typed
    new=true
  else
    last=$(versions | head -1)
    if [[ -n $last ]]; then
      number=$((${last##*.} + 1))
    else
      number=0
    fi
    # A number that's on a public image without a git tag or a claim (pushed by hand) is left
    # out: versions are never overwritten.
    while on_public "v$xy.$number"; do
      number=$((number + 1))
    done
    version=v$xy.$number
    new=true
  fi

  # 3. Check all three before anything changes.
  for i in 0 1 2; do
    app=${APPS[$i]}
    have=$(digest_of "$(public_image "$app"):$version")
    if [[ -n $have && $have != "${digests[$i]}" ]]; then
      fail "$(public_image "$app"):$version exists already and is another image (${have:7:12})." \
        "Versions are never overwritten: Release stable can take another version."
    fi
    tag_now[i]=$(tag_commit "$app" "$prefix$version")
    if [[ -n ${tag_now[$i]} && ${tag_now[$i]} != "${revisions[$i]}" ]]; then
      fail "$app: the git tag $prefix$version is on ${tag_now[$i]:0:8} already, not on" \
        "${revisions[$i]:0:8}. Versions are never overwritten: Release stable can take another version."
    fi
    need_tag[i]=false
    if [[ -z ${tag_now[$i]} ]]; then
      need_tag[i]=true
    fi
    stable_now[i]=''
    need_stable[i]=false
    if [[ $kind == stable ]]; then
      stable_now[i]=$(tag_commit "$app" "$stable_tag")
      if [[ -n ${stable_now[$i]} ]] &&
        ! git -C "$repos/$app" merge-base --is-ancestor "${stable_now[$i]}" "${revisions[$i]}"; then
        fail "$app: $stable_tag is on ${stable_now[$i]:0:8}, which $line-tested" \
          "(${revisions[$i]:0:8}) doesn't contain. Stable never goes back."
      fi
      if [[ ${stable_now[$i]} != "${revisions[$i]}" ]]; then
        need_stable[i]=true
      fi
    fi
    for j in "${!pointers[@]}"; do
      name=${pointers[$j]}
      was=$(describe "$app" "$name")
      from[i * 2 + j]=$was
      if [[ $was =~ ^v[0-9] && $was != "$version" &&
        $(printf '%s\n' "$was" "$version" | sort -V | tail -1) != "$version" ]]; then
        fail "$(public_image "$app"):$name is $was, newer than $version. Pointers never go back."
      fi
    done
    if ${need_tag[$i]} || ${need_stable[$i]}; then
      check_tag_workflows "$app" "${revisions[$i]}"
    fi
  done

  # The plan.
  if [[ $dry == true ]]; then
    say "### Dry run: Release $kind on $line (nothing changes)"
  else
    say "### Release $kind on $line"
  fi
  say
  if ! $official; then
    say "Rehearsal (repo variable PUBLIC_NAMESPACE). Official images: $(official_namespace)."
    say
  fi
  if $new; then
    say "- version: **$version**, new"
  else
    say "- version: **$version**, which these three have from an earlier release"
  fi
  say "- tested: the three $line-tested, green together on $at"
  for i in 0 1 2; do
    app=${APPS[$i]}
    say "- $app"
    say "  - image: \`$(internal_image "$app")@${digests[$i]}\`"
    say "  - commit: \`${revisions[$i]}\`"
    say "  - \`$(public_image "$app")\`:"
    if [[ -z $(digest_of "$(public_image "$app"):$version") ]]; then
      say "    - $version: new"
    else
      say "    - $version: there already"
    fi
    for j in "${!pointers[@]}"; do
      say "    - ${pointers[$j]}: ${from[i * 2 + j]} → $version"
    done
    say "  - git tags:"
    if ${need_tag[$i]}; then
      say "    - $prefix$version: new, on ${revisions[$i]:0:8}"
    else
      say "    - $prefix$version: there already"
    fi
    if [[ $kind == stable ]]; then
      if [[ -z ${stable_now[$i]} ]]; then
        say "    - $stable_tag: new, on ${revisions[$i]:0:8}"
      elif ${need_stable[$i]}; then
        say "    - $stable_tag: ${stable_now[$i]:0:8} → ${revisions[$i]:0:8}"
      else
        say "    - $stable_tag: there already"
      fi
    fi
  done

  if [[ $dry == true ]]; then
    say
    say "Dry run: nothing changed. Run it again without dry run to release."
    return
  fi

  changed=false
  as_release_app

  # 4. Claim the version, first: if this is refused, nothing has changed. From here on a second
  # run finds the claim and continues with the same version.
  if $new; then
    jq -n --arg version "$version" --arg line "$line" --arg kind "$kind" \
      --argjson images "$(set_json)" --arg run "$(run_url)" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{version: $version, line: $line, first: $kind, images: $images, run: $run, at: $at}' |
      data_write "$claims/$version.json" "$prefix$version: $(set_key)" ||
      fail "Claiming $version failed, so nothing changed. Run the button again."
    changed=true
  fi

  # 5. The git tags. Pushed as the release App, so they start the workflows check_tag_workflows
  # looked at. Never more than two tags per push: GitHub starts nothing for more than three.
  for i in 0 1 2; do
    app=${APPS[$i]}
    repo=$repos/$app
    local refs=() others=''
    for j in 0 1 2; do
      if [[ $j != "$i" ]]; then
        others="$others${others:+, }${APPS[$j]} ${revisions[$j]:0:8}"
      fi
    done
    if ${need_tag[$i]}; then
      git -C "$repo" tag --annotate --message "Release $kind $version

Image:  $(public_image "$app"):$version
Digest: ${digests[$i]}
Tested: $(internal_image "$app"):$line-tested (nightly e2e, $at)
With:   $others
Run:    $(run_url)" "$prefix$version" "${revisions[$i]}"
      refs+=("refs/tags/$prefix$version")
    fi
    if ${need_stable[$i]}; then
      git -C "$repo" tag --force --annotate --message "$stable_tag = $version

Run: $(run_url)" "$stable_tag" "${revisions[$i]}" >/dev/null
      refs+=("+refs/tags/$stable_tag")
    fi
    if ((${#refs[@]})); then
      if ! git -C "$repo" push --atomic origin "${refs[@]}"; then
        fail "Pushing the git tags to $app failed. Run the button again: it continues where it" \
          "stopped, with $version."
      fi
      changed=true
    fi
  done

  # 6. The public names. The versions first, so a pointer never points at an image without one.
  # If a copy fails, running the button again continues: the version is claimed.
  for i in 0 1 2; do
    publish "$i" "$version"
  done
  for name in "${pointers[@]}"; do
    for i in 0 1 2; do
      publish "$i" "$name"
    done
  done

  say
  if $changed; then
    say "Released $version."
  else
    say "Nothing to do: everything was there already."
  fi
  for i in 0 1 2; do
    app=${APPS[$i]}
    say "- \`$(public_image "$app")\`: v$xy-stable = $(describe "$app" "v$xy-stable")," \
      "v$xy-latest = $(describe "$app" "v$xy-latest")"
  done
}

case ${1:-} in
  line) read_line ;;
  target) publish_target ;;
  latest | stable) release "$1" ;;
  *)
    echo "Usage: $0 line | target | latest | stable" >&2
    exit 2
    ;;
esac
