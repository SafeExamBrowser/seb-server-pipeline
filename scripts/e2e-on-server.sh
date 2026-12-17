#!/usr/bin/env bash
# PLACEHOLDER: the e2e server (sebserver-auto) isn't linked yet. See README.md, "Placeholders".
#
# Will run exactly the three images of a line (by digest) on the e2e server, on fresh data, and
# the GUI's full (real-backend) e2e suite against them. The nightly e2e calls it when the repo
# variable E2E_MODE is "server"; until then the nightly tests the GUI image inside the GitHub
# runner instead.
#
# Usage: e2e-on-server.sh <set>
#   <set> is the three as JSON, as nightly-e2e.sh pin writes it:
#   {"<repo>": {"digest": "sha256:…", "revision": "<commit>"}, …}
#
# Still to find out before it can be written (how the servers get the images is the deployment's
# part):
# - how a job gets three exact digests onto the e2e server, and hears back which digests run and
#   that they're healthy
# - how the data is wiped before each line's run: seb-server's e2e profile wipes and seeds its
#   database at startup, sps can't wipe its own, so it's dropped from outside
# - whether GitHub can reach the server, or the job needs our own runner inside ETH
#   (a self-hosted runner must never take pull-request workflows: public repos, fork PRs)
set -euo pipefail

echo "::error::e2e-on-server.sh is a placeholder: the e2e server isn't linked yet." \
  "Remove the repo variable E2E_MODE to test inside the runner." >&2
exit 1
