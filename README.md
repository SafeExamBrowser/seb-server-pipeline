# The shared pipeline

How the images of `seb-server-gui`, `seb-server` and `seb-screen-proctoring-server` (sps) are
built, tested and released. In short: **pushes build, nights test, buttons publish**, and the
three images are tested, promoted and released **as a set**. Every push to `development` or the
release line (`dev-x.y`) of one of the three repos builds one image. Testing and releasing only
add names to the images; they're never rebuilt, so what was tested is byte for byte what gets
released. The one exception is **Release dev images**: it builds branches for a test server
outside the pipeline, and nothing in the pipeline ever uses those images.

**State:** live since 21 Dec 2026. The three repos build with it, the nightly tests, and the
buttons publish to `docker.io/sebadmin`. All of it has run on GitHub, the release buttons against
a rehearsal account so far; New release line hasn't run yet. Rows marked **placeholder** wait for
the e2e server.

## What's where

| Repo                        | Has                                                                                                                           |
| --------------------------- | ----------------------------------------------------------------------------------------------------------------------------- |
| this one                    | the shared build and `allowed-source`, the nightly e2e, the four buttons, the scripts, the rulesets                           |
| each of the three app repos | its own PR checks (`pr.yml`, one required job `checks`), and two callers of a few lines: `image.yml` and `allowed-source.yml` |

The callers name this repo and `@main`, so a change merged here reaches all three repos and both
lines at once. That's why this repo exists: copies would have to stay byte-identical in
3 repos × (`development` + every `dev-x.y`).

## Workflows

| File                             | Runs on                                                                     | Does                                                                                                                                                               |
| -------------------------------- | --------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `workflows/build.yml`            | called by an app repo's `image.yml` on a push to `development` or `dev-x.y` | Builds that repo's `Dockerfile`, pushes `ghcr…/<repo>:<branch>`; deletes old untagged versions. With `scan: true` (the GUI) the Shai-Hulud scan runs first         |
| `workflows/allowed-source.yml`   | called by an app repo's `allowed-source.yml` on every PR                    | Required check: which branch may be merged into which                                                                                                              |
| `workflows/nightly-e2e.yml`      | every night at 01:23 UTC, and by hand                                       | One line after the other: pin the three images, test them, note the result; if green, move the three `<line>-tested` to them                                       |
| `workflows/release-latest.yml`   | button                                                                      | Give the three `dev-x.y-tested` one version `vX.Y.Z` (their own or the next free one), publish them, move `vX.Y-latest` there; git tag `vX.Y.Z` in the three repos |
| `workflows/release-stable.yml`   | button                                                                      | The same, but moves `vX.Y-stable` and `vX.Y-latest`; git tags `vX.Y.Z` and `vX.Y-stable`                                                                           |
| `workflows/dev-images.yml`       | button                                                                      | Build one branch per repo, push the three to Docker Hub as `dev-testing` (or the name typed in). No git tag, no version                                            |
| `workflows/new-release-line.yml` | button                                                                      | Create `dev-x.y` from `development` in the three repos                                                                                                             |
| `workflows/pr.yml`               | PRs into `main` of this repo                                                | Required check `checks`: shellcheck, actionlint and the rehearsal                                                                                                  |

The buttons are under Actions in this repo. They always run from `main`; the release line is
typed in.

## Images

Builds and tested builds are private, on ghcr. Releases are public, on Docker Hub, where the
servers and the institutions pull them from. Dev images are on Docker Hub too, so a test server
outside the pipeline can pull them without a ghcr login.

|               | seb-server-gui                           | seb-server                           | seb-screen-proctoring-server                           |
| ------------- | ---------------------------------------- | ------------------------------------ | ------------------------------------------------------ |
| ghcr, private | `ghcr.io/safeexambrowser/seb-server-gui` | `ghcr.io/safeexambrowser/seb-server` | `ghcr.io/safeexambrowser/seb-screen-proctoring-server` |
| Docker Hub    | `sebadmin/seb-server-gui`                | `sebadmin/seb-server`                | `sebadmin/seb-sps`                                     |

| Name                                   | Where      | Moved by                                                              | Used by                                                                        |
| -------------------------------------- | ---------- | --------------------------------------------------------------------- | ------------------------------------------------------------------------------ |
| `development`, `dev-x.y`               | ghcr       | every push to that repo's branch (`build.yml`), each image on its own | nightly e2e                                                                    |
| `development-tested`, `dev-x.y-tested` | ghcr       | a green nightly e2e, all three together                               | the release buttons                                                            |
| `vX.Y.Z`                               | Docker Hub | the button that gives the three their version; never moves            | prod, institutions pinning a version                                           |
| `vX.Y-stable`                          | Docker Hub | Release stable, all three                                             | institutions following the newest stable release                               |
| `vX.Y-latest`                          | Docker Hub | Release latest and Release stable, all three                          | institutions following the newest release (uat may not have signed it off yet) |
| `dev-testing` or a name typed in       | Docker Hub | Release dev images, rebuilt from source; every run replaces the three | test servers outside the pipeline; not tested, not a release                   |

There's deliberately no plain `latest`, so pulling without a tag never gets a dev image. Which
server runs which name isn't decided here.

Every image built by `build.yml` records the commit it was built from in the label
`org.opencontainers.image.revision`. The two servers also compile `<branch>-<short sha>` in as
their version (the build argument `VERSION` of their `Dockerfile`), so a released server reports
e.g. `dev-3.0-1a2b3c4`. The release version isn't written into an image: releasing only copies.

`build.yml` only builds the newest commit of a branch. A run of an older commit that's started
again (Actions › Re-run all jobs) builds nothing and says so, so a branch's name never goes back
to an older build. The run of the newest commit can be started again.

**The line.** The pipeline has two lines: `development` and the current release line, the newest
`dev-x.y` that all three repos have. As soon as a newer one exists in all three, the line before
it isn't tested or released any more.

## Nightly e2e

Every night at 01:23 UTC, and by hand: Actions › Nightly e2e › Run workflow. For each line
(`development`, then the release line), one after the other:

1. Pins the line's three images by digest and reads the commits they were built from. A push
   during the run can't change what's tested.
2. Skips the line if exactly these three already have a result. A red one stays until one of the
   three changes, or until a run by hand with **Test three with a red result again** ticked (e.g.
   after a flaky failure). A run that couldn't test (setup failed, cancelled) notes nothing, and
   the next run tests the three again.
3. Checks out the GUI commit of those three (tests and app match), starts the GUI image in the
   runner with dummy backend settings and runs the mocked suite against it. The servers' images
   are pinned and promoted with it, but nothing starts them yet: that's the **placeholder** below.
4. Uploads the Playwright report (`e2e-report-<line>`, kept 30 days) and notes the result for
   these three (see "The notes").
5. Puts the three `<line>-tested` names on the newest three that went green together. After a
   green run that's exactly what ran (for an image that didn't change, nothing moves). After a red
   run none moves.

So the three `-tested` names are the last three that were green together. Three things keep
that true:

- What's promoted is what was pinned, not what's newest when the tests end.
- Moving three names can stop halfway. The note "these three went green" is written before the
  names move. The release buttons refuse three without that note, and the next nightly run
  finishes the move (step 5) without testing again.
- Results are remembered per three, not per commit: a commit can be green with one partner and
  red with the next. There's no ✓/✗ on a commit any more.

## Releasing

Actions › **Release latest** or **Release stable** › Run workflow. Type the release line
(`dev-3.0`). **Dry run** is ticked by default: the run's summary shows what would happen (the
version, and per repo the image, the commit and which names and tags move) and nothing changes.
Untick it to release.

Both buttons take the three `dev-x.y-tested` images:

1. Pin them by digest and read the commits they were built from. Refuse them if they have no
   note that they went green together.
2. Give them one version `vX.Y.Z`: the one these three got from an earlier release, else the next
   free one. Three images never get two versions as a set. An image that didn't change since the
   last release gets the new version too, next to its old one.
3. Check everything in all three repos and images (the list below) before anything changes.
4. Claim the version: a note that says which three it belongs to. From here on, a second run
   continues with the same version.
5. Git: an annotated tag `vX.Y.Z` on each of the three commits; Release stable also moves the tag
   `vX.Y-stable` there. The tag's message says which button made it and which commits of the other
   two repos it was released with.
6. Publish the three as `vX.Y.Z`, then move the pointers there: Release latest moves
   `vX.Y-latest`, Release stable moves `vX.Y-stable` and `vX.Y-latest`.

So Release latest gives the tested three a new number. Release stable reuses that number if the
same three are still the tested ones; if newer ones went green in between, those get the next
number. A number alone doesn't mean stable, and there are no `-rc` or `-hf` names.

Release stable can also take a version (instead of the next free one) and the commits uat signed
off, one per repo; it refuses if a `dev-x.y-tested` is another commit by then.

Both refuse

- a line that isn't the current release line,
- if one of the three has no `dev-x.y-tested`, or its commit isn't on the branch,
- three that never went green together,
- a version that's taken: one with a git tag in any of the three repos or a claim, or one that's
  on Docker Hub as another image. Versions are never overwritten,
- if `vX.Y-latest` or `vX.Y-stable` would go back to an older version,
- if the git tags would start a workflow that isn't disabled (see "The old tag builds").

If a run fails halfway, run it again: it skips what's done. If no version was typed, the next
free number leaves out a number that's on Docker Hub without a git tag.

GitHub Releases stay by hand: write the entry for the tag the button made. A release with a new
tag made in the web UI is refused by the tag ruleset.

### The release App

Everything the pipeline writes in git, it writes as one GitHub App: the git tags and new
`dev-x.y` branches in the three repos, and the notes in this one. Not with the workflow's own
token (`GITHUB_TOKEN`): that one only reaches this repo, what it pushes starts no workflow, and
it may not push a tag on a commit whose `.github/workflows/` differs from the newest commit of
every branch (GitHub: "refusing to allow a GitHub App to create or update workflow … without
`workflows` permission").

- Permissions: Contents and Workflows, read and write. Installed on the three repos and this
  one. It needs no Actions permission: whether a workflow of a public repo is disabled, anybody
  may read. If one of the three repos ever became private, it would need Actions: read.
- Repo variable `RELEASE_APP_CLIENT_ID` (its Client ID), secret `RELEASE_APP_PRIVATE_KEY` (a
  private key), both in this repo. If the key is lost: generate a new one on the App's page,
  replace the secret, delete the old key there. Each run gets a token that ends with the job.
- Unlike `GITHUB_TOKEN`'s, the App's pushes start workflows: a new `dev-x.y` starts the image
  build, and a tag starts every workflow of the tagged commit that listens to tag pushes.
- Only the App may create, move or delete tags, create a `dev-x.y`, and write the notes
  (`rulesets/`). It has no bypass of the PR and check rules.

The images aren't read with the App: ghcr takes the workflow's own token, and this repo is listed
under each of the three packages (Package settings › Manage Actions access, role Write).

### Rehearsal

While the repo variable `PUBLIC_NAMESPACE` is set, the three buttons that publish (Release latest,
Release stable, Release dev images) publish there instead of `docker.io/sebadmin`, e.g. to a
private Docker Hub account:

- `PUBLIC_NAMESPACE`: the registry and the account, e.g. `docker.io/<account>`. Create the three
  repositories there first (`seb-server-gui`, `seb-server`, `seb-sps`), as private: a push would
  create them with the account's default visibility.
- Secrets `REHEARSAL_REGISTRY_USERNAME` and `REHEARSAL_REGISTRY_TOKEN`: the account and an access
  token with Read & Write.
- Git tags get the prefix `rehearsal/` (`rehearsal/v3.0.3`, `rehearsal/v3.0-stable`) and the
  claims go to `rehearsal/versions/` in the notes, so the real ones stay untouched. The versions
  continue from the real ones. The tag messages name the images, so the rehearsal account is
  visible in them until the tags are deleted when going live.
- In the run's log and summary, account names show as `***`: GitHub hides secret values. The
  "Rehearsal" line and the `rehearsal/` prefix say which it is.

To go live: delete the variable and the two secrets, delete the rehearsal's git tags in the three
repos (`git push origin --delete $(git ls-remote --tags --refs origin 'refs/tags/rehearsal/*' |
cut -f2)`), and revoke the token on the rehearsal account. Only the release App may delete a tag
(ruleset `tags`): disable that ruleset for the minute the deletion takes. The claims under
`rehearsal/` don't count without the variable.

### The old tag builds

The old way was tag-driven in all three repos: a git tag rebuilt the image from the tagged commit
and pushed it to Docker Hub under the tag's name. Those workflows are deleted: the GUI's on
2 Dec 2026, `buildReporting.yml` in seb-server and `build.yml` in sps on 21 Dec 2026 (on
`development` and `dev-3.0`, with the `docker/Dockerfile` they built from).

Commits from before that still have the files, and so do the archive branches and older lines.
A tag on such a commit would start them. Two things keep them from running:

- **Nobody can push a tag by hand** (ruleset `tags`); only the release App can.
- **The buttons refuse** to tag a commit that has a workflow which listens to tag pushes and
  isn't disabled. GitHub calls the deleted ones "deleted" (or forgets them) and won't disable
  them any more, so a commit from before the removal can't be released. The buttons only ever tag
  `dev-x.y-tested`, which moves forward.

Disabling the servers' two right before deleting their files didn't keep them disabled: GitHub
reported both as deleted afterwards. Only the GUI's `docker-build-push.yml` (its tag build before
20 Nov 2026) is still disabled. Never enable it again, and never switch the tag ruleset off for
more than a quick fix by hand.

Still to do, by hand:

1. Tell whoever maintains `seb-server-setup`: it references the Docker Hub names `demo` and
   `sprint-testing`, which nothing updates by itself any more. Release dev images can, with that
   name.
2. `sebadmin/seb-server-gui-auto-testing` on Docker Hub isn't built any more (last in May 2026):
   delete it once nobody pulls it.

## Dev images

For a test server outside the pipeline, e.g. to try a feature branch before it's merged: Actions ›
**Release dev images** › Run workflow.

- **Name**: `dev-testing` by default. The images become `sebadmin/seb-server-gui:<name>`,
  `sebadmin/seb-server:<name>` and `sebadmin/seb-sps:<name>`, and the next run with the same name
  overwrites them. Type another one (e.g. `dev-<feature>`) to keep two sets side by side.
- **A branch per repo**: `development` by default.

Every run builds and publishes all three, never one alone: it builds the three first and only
pushes when all three built. The GUI's branch is scanned as in its builds. No git tag, no version:
the nightly e2e and the release buttons never look at these images, so they're neither tested nor
a real release. Like everything on Docker Hub they're public. The names of the release pipeline
(`v…`, `latest`, `stable`, `development`, `dev-x.y`, `…-tested`) are refused, so a dev image can't
overwrite a release. The run's summary shows the branch, commit and digest of each; the label
`org.opencontainers.image.revision` has the commit too.

## New release line

Actions › **New release line** › Run workflow, with the number, e.g. `3.2`. **Dry run** is ticked
by default. It creates `dev-3.2` at the head of `development` in each of the three repos, as the
release App; the new branches start their image builds. Creating a `dev-x.y` by hand is refused
(`rulesets/new-release-lines.json`).

It refuses a number that isn't newer than every line there is, and a line that exists already.
If it stops after one or two repos, run it again: a `dev-x.y` without commits of its own is taken
as what the earlier run left, and the run continues with the rest. A branch can't be taken back:
the release-lines ruleset forbids deleting it.

When all three repos have the new line, it's the current one: the nightly tests `development`
and the new line, and the release buttons only take the new line.

## The notes

What the pipeline has to remember is in small JSON files on the branch `data` of this repo. Only
the scripts write there, as the release App (`rulesets/pipeline/data.json`). Each note is one
commit, so `git log origin/data` is the history.

| File                        | Says                                                                          | Written by      |
| --------------------------- | ----------------------------------------------------------------------------- | --------------- |
| `nightly/<line>/<key>.json` | these three images ran together in the nightly e2e, and went `green` or `red` | nightly e2e     |
| `versions/<version>.json`   | this version belongs to these three images (the claim)                        | release buttons |
| `rehearsal/versions/…`      | the same, for a rehearsal                                                     | release buttons |

`<key>` is the start of the three digests, in the order GUI, seb-server, sps. To let the nightly
test three again that it wrongly noted as green, delete their note by hand (needs the ruleset
switched off for a moment); a red one is tested again with the checkbox.

## Scripts

| File                          | Does                                                                                    |
| ----------------------------- | --------------------------------------------------------------------------------------- |
| `scripts/images.sh`           | The three apps and their image names, in one place (sourced by the other scripts)       |
| `scripts/common.sh`           | What the scripts share: reading and copying images, the three as a set, the notes       |
| `scripts/build.sh`            | The shared build: one image, pushed to ghcr under the branch name                       |
| `scripts/ghcr-cleanup.sh`     | Deletes old untagged ghcr versions, keeps the newest 20; tagged ones are never touched  |
| `scripts/nightly-e2e.sh`      | The nightly e2e, per line: pin, skip, test, note, move the three `-tested`              |
| `scripts/release.sh`          | The release buttons: pin, version, check, claim, git tags, publish                      |
| `scripts/dev-images.sh`       | Release dev images: checks the name, builds the three, pushes the three                 |
| `scripts/new-release-line.sh` | New release line: checks, creates `dev-x.y` in the three repos                          |
| `scripts/apply-rulesets.sh`   | Applies `rulesets/` to the four repos; dry run by default (see `rulesets/README.md`)    |
| `scripts/e2e-on-server.sh`    | **Placeholder**: run the three images on the e2e server and the full suite against them |
| `rehearsal/rehearsal.sh`      | The rehearsal without GitHub (next section)                                             |

The scripts run with bash 3.2 too, so the rehearsal works on a Mac.

## Rehearsal without GitHub

```sh
rehearsal/rehearsal.sh          # a few minutes; needs docker, git and jq
rehearsal/rehearsal.sh --keep   # leaves the registry and the repos in place to look at
```

It runs the scripts above against a registry on localhost (in place of ghcr and Docker Hub) and
local git repos (in place of the three repos and this one), and checks after every step where
the names, tags and notes are: three builds, and an older one that's started again; a green
night moves all three and a red one none;
Release latest gives one version; Release stable reuses it; three newer ones get the next
number; runs that stop halfway (the nightly, the git tags, the images, a new line) and are run
again; versions that are taken; New release line; dev images; and the rehearsal mode. It ends
with 0 only if every check passed, and it's this repo's PR check.

It can't reach the real projects: docker runs with an empty config, a wrapper refuses every call
that names `ghcr.io` or `docker.io`, `gh` is a stand-in, and the only git remotes are local.

What it doesn't cover: the workflow files themselves (triggers, permissions, tokens, checkouts),
ghcr's and Docker Hub's access rules, the rulesets, and the nightly's test step.

## Placeholders

These wait for the e2e server. Each has one switch, so nothing else needs to change.

| What                       | Needs                                                                                                  | Switch                          |
| -------------------------- | ------------------------------------------------------------------------------------------------------ | ------------------------------- |
| `scripts/e2e-on-server.sh` | how a job gets three exact digests onto the e2e server, fresh data for each line's run, the full suite | repo variable `E2E_MODE=server` |
| Where the nightly e2e runs | GitHub-hosted if the e2e server is reachable, else our own runner inside ETH                           | `runs-on` in `nightly-e2e.yml`  |

Until `E2E_MODE=server`, "tested" means: the GUI image of the three passed the mocked suite. With
the server it means: the three ran together on the e2e server, on fresh data, and the GUI's full
suite, taken from the GUI commit of those three, passed.

## What this repo needs on GitHub

| What                                                               | Where                                                  | For                                                              |
| ------------------------------------------------------------------ | ------------------------------------------------------ | ---------------------------------------------------------------- |
| This repo is public                                                |                                                        | a public repo can only call reusable workflows from a public one |
| The release App, installed on the four repos                       | org settings › GitHub Apps                             | git tags, new lines, the notes                                   |
| Variable `RELEASE_APP_CLIENT_ID`, secret `RELEASE_APP_PRIVATE_KEY` | this repo › Settings › Secrets and variables › Actions | the nightly and the buttons                                      |
| Secrets `DOCKERHUB_ADMIN_USERNAME`, `DOCKERHUB_ADMIN_TOKEN`        | the same                                               | publishing to `sebadmin/…`                                       |
| Variable `PUBLIC_NAMESPACE`, secrets `REHEARSAL_REGISTRY_*`        | the same                                               | only while rehearsing                                            |
| Variable `E2E_MODE`                                                | the same                                               | only once the e2e server is linked                               |
| This repo under "Manage Actions access", role Write                | each of the three ghcr packages › Package settings     | the nightly moves `-tested`, the buttons read                    |
| The rulesets                                                       | `scripts/apply-rulesets.sh`                            | see `rulesets/README.md`                                         |

Scheduled workflows of a public repo are switched off by GitHub after 60 days without activity in
the repo. If the nightly stopped coming: Actions › Nightly e2e › Enable workflow.

## Rules for changing things

- **A change here is live for all three repos and both lines when it's merged.** There's no
  second step. Run the rehearsal before, and say in the PR what you couldn't rehearse.
- **The callers in the app repos stay byte-identical on `development` and every `dev-x.y`**
  (`image.yml`, `allowed-source.yml`, `pr.yml`). Otherwise back-merges conflict. Copy with
  `git checkout origin/development -- <file>` on a branch cut from `dev-x.y`.
- **Job names are check names.** A job in a called workflow shows up as
  `<calling job> / <job>`, and the rulesets name `checks` and `allowed-source / allowed-source`.
  Renaming one of those jobs, here or in a caller, leaves every open PR waiting.
- **No `paths:` or `branches:` filters on required checks**: a skipped required check stays
  pending and blocks the merge. A job skipped by its `if:` counts as passed.
- **Workflow files stay flat in `.github/workflows/`**: GitHub doesn't read subfolders.
- **A self-hosted runner must never take pull-request workflows** (public repos, fork PRs): only
  scheduled and manual ones.
- **Never more than three git tags in one push**: GitHub starts no workflow for them then.
