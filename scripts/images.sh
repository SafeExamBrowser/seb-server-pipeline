# shellcheck shell=bash
# The three apps of the pipeline and their image names, in one place. Source it, don't run it:
#   . scripts/images.sh
# See README.md.

# The three apps, by the name of their repo. Tested, promoted and released as a set, always in
# this order.
# shellcheck disable=SC2034 # used by the scripts that source this file
APPS=(seb-server-gui seb-server seb-screen-proctoring-server)

# How an app is called in the buttons' inputs and in env names (GUI_BRANCH, SERVER_COMMIT, …).
short() {
  case $1 in
    seb-server-gui) echo gui ;;
    seb-server) echo server ;;
    seb-screen-proctoring-server) echo sps ;;
  esac
}

# The organisation the three repos and their ghcr packages belong to: the one this repo is in.
# A fork gets its own.
owner() {
  echo "${GITHUB_REPOSITORY_OWNER:?GITHUB_REPOSITORY_OWNER is not set}"
}

# An app's git repo. GIT_BASE points at other remotes (rehearsal.sh: local repos).
remote() {
  echo "${GIT_BASE:-${GITHUB_SERVER_URL:-https://github.com}/$(owner)}/$1.git"
}

# Builds and tested builds (development, dev-3.0, development-tested, …): private, on ghcr, named
# after the app's repo. Lower-cased because ghcr requires it. INTERNAL_NAMESPACE points at another
# registry (rehearsal.sh: one on localhost).
internal_image() {
  echo "${INTERNAL_NAMESPACE:-ghcr.io/$(owner)}/$1" | tr '[:upper:]' '[:lower:]'
}

# Released versions (v3.0.3, v3.0-stable, v3.0-latest) and dev images: public, on Docker Hub, where
# the servers and the institutions pull them from. sps has a shorter name there.
# OFFICIAL_NAMESPACE is only for rehearsal.sh, which plays Docker Hub with a registry on localhost.
official_namespace() {
  echo "${OFFICIAL_NAMESPACE:-docker.io/sebadmin}"
}

public_name() {
  case $1 in
    seb-screen-proctoring-server) echo seb-sps ;;
    *) echo "$1" ;;
  esac
}

official_image() {
  echo "$(official_namespace)/$(public_name "$1")"
}

# Where the buttons publish. The repo variable PUBLIC_NAMESPACE points them at another account to
# rehearse, e.g. docker.io/<account> with three private repositories (see release.sh).
public_namespace() {
  echo "${PUBLIC_NAMESPACE:-$(official_namespace)}"
}

public_image() {
  echo "$(public_namespace)/$(public_name "$1")"
}
