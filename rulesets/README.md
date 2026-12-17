# Rulesets

A reviewable copy of the repository rulesets of the three app repos (`seb-server-gui`,
`seb-server`, `seb-screen-proctoring-server`) and, in `pipeline/`, of this repo. **GitHub never
reads this folder.** After changing a file here, apply it:

```sh
scripts/apply-rulesets.sh            # dry run: shows per repo what's the same, what differs, what's new
scripts/apply-rulesets.sh --apply    # updates the rulesets with these names, creates the missing ones
scripts/apply-rulesets.sh --apply seb-server   # one repo only
```

The script needs `gh`, logged in as somebody who may administer the repos. It finds a ruleset by
its name, never deletes one, and reports rulesets on GitHub that have no file here.

## The three app repos (the same files for all three)

| File                     | Branches or tags                      | Rules                                                              | Bypass          |
| ------------------------ | ------------------------------------- | ------------------------------------------------------------------ | --------------- |
| `development.json`       | `development`                         | PR, required check `checks`                                        | nobody          |
| `release-lines.json`     | `dev-[0-9]*` (e.g. `dev-3.0`)         | PR, required checks `checks` and `allowed-source / allowed-source` | nobody          |
| `main.json`              | `main` and `master`                   | PR, required check `allowed-source / allowed-source`               | nobody          |
| `new-release-lines.json` | `dev-[0-9]*`                          | creating one is restricted                                         | the release App |
| `tags.json`              | every tag                             | creating, moving and deleting is restricted                        | the release App |

The first three: PR required, merge commits only, no force push, no deletion, conversations
resolved, empty bypass list.

`tags.json`: only the release App may create, move or delete a tag. The release buttons push
their tags with it. A tag pushed by hand is refused ("Cannot create ref due to creations being
restricted"), so it can't start a workflow of an older commit (`README.md` › The old tag
builds), and a GitHub Release with a new tag made in the web UI is refused too. To move or delete
a tag by hand anyway, set `enforcement` to `disabled` first and back to `active` afterwards.

`new-release-lines.json`: only the release App may create a `dev-x.y`, so a line always starts
in all three repos, from `development`, with the button. It's a ruleset of its own, so the App
gets no bypass of the PR and check rules on those branches (`release-lines.json`).

## This repo (`pipeline/`)

| File        | Branch | Rules                                                  | Bypass          |
| ----------- | ------ | ------------------------------------------------------ | --------------- |
| `main.json` | `main` | PR, required check `checks` (the rehearsal)            | nobody          |
| `data.json` | `data` | creating, pushing to and deleting it is restricted     | the release App |

`data` holds the pipeline's notes (`README.md` › The notes): which three images went green
together, and which three a version belongs to. Only the scripts write there.

## The release App's id

The bypass in `tags.json`, `new-release-lines.json` and `pipeline/data.json` is the release App,
by its id (`actor_id`, the App ID on the App's page; today 5933761, `seb-server-gui-release`).
The script prints the App it finds for that id. If the App is replaced, change the id in the
three files, or pass it once: `RELEASE_APP_ID=<id> scripts/apply-rulesets.sh`.

## Why some settings are the way they are

- **Merge commits only, everywhere.** Back-merges and releases must be merge commits: a squash
  loses the link to `dev-3.0`, and the next back-merge hits the same conflicts again. No rebase
  either, so a commit on a line is the commit that was reviewed.
- **No bypass in the PR and check rulesets**, for nobody: everything goes through a PR.
- **`main.json` names `main` and `master`**: seb-server's archive branch is `master`, the other
  two have `main`. A repo simply doesn't have the other one.
- **0 required approvals** while only one dev is active (nobody can approve their own PR).
  Raise to 1 in `development.json` when the team is back.
- **`strict_required_status_checks_policy: false`** ("branch must be up to date") everywhere.
  With it on, a back-merge `dev-3.0` → `development` would first need `development` merged
  into `dev-3.0`, and a release merge `dev-3.0` → `main` would need `main` merged into
  `dev-3.0`.
- **`dev-[0-9]*`, never `dev-*`**: `dev-*` would also match a branch called `dev-e2e-tests`.
- **`do_not_enforce_on_create: true`** on release lines, so a new `dev-3.2` can be created
  before any check has run on it.
- **The release-lines deletion rule** keeps `dev-3.0` alive when a `dev-3.0` → `development`
  back-merge or a `dev-3.0` → `main` release PR is merged ("Automatically delete head branches"
  is on, and rulesets prevent it). With an empty bypass list, even admins can't delete a
  `dev-x.y` branch without editing the ruleset first.
- **Check results belong to the commit, not the PR.** The newest result for a check name on a
  commit counts for every PR with that head commit. `allowed-source` handles this itself: every
  run checks all open PRs on the commit and fails if any of them isn't allowed (close that PR,
  then re-run the check). `checks` doesn't: if one branch is open as a PR into both
  `development` and `dev-3.0`, the newest run counts for both PRs.
- Status checks from GitHub Actions need `"integration_id": 15368`. The check names are job
  names: `checks` is the job in each repo's own `pr.yml`; `allowed-source / allowed-source` is
  the calling job in each repo's `allowed-source.yml`, then the job in this repo's
  `allowed-source.yml`.
- **Change the required check names in the same step as the workflows land**, or open PRs wait
  for checks that never come.
- **Never enable "Require review from Code Owners"** as long as a repo's `CODEOWNERS` only has
  placeholder handles.

## Not tried yet

Whether the release App can create a `dev-x.y` while `release-lines.json` requires a PR on those
branches. The App is the bypass of the creation rule, but has none of the PR rule, and GitHub's
docs don't say whether the PR rule looks at a new branch that points at an existing commit. Try
it with the dry run off in a repo where it doesn't matter before the first real line.
