#!/usr/bin/env bash
# Puts one image live on the server, and goes back to the previous one if it doesn't become healthy.
# The deploy workflow sends this script over SSH, so only compose.yml, .env, data/ and backups/ live there.
#
#   release.sh <folder> <image>
#
# <folder> is relative to the deploy user's home. <image> must be an exact version (name@sha256:...), so what was tested is what runs.
set -euo pipefail

# Everything is in a function because the script arrives on standard input. Bash then reads all of it before starting,
# and a command that also reads standard input can't swallow the rest.
main() {
  dir=${1:?folder}
  image=${2:?image}
  [[ $image == *@sha256:* ]] || { echo "Use an exact image (name@sha256:...), not a tag: $image"; exit 1; }
  cd "$dir" || { echo "There is no $dir on this server. Set it up first; see deploy/README.md."; exit 1; }
  for f in compose.yml .env; do
    [ -e "$f" ] || { echo "$dir/$f is missing. See deploy/README.md."; exit 1; }
  done
  mkdir -p data backups

  # Two releases at once would race over which image is the previous one.
  if command -v flock >/dev/null; then
    exec 9>.release.lock
    flock -n 9 || { echo "Another release is running here."; exit 1; }
  fi

  compose() { docker compose --env-file .env --env-file .release.env -f compose.yml "$@"; }
  use() { printf 'ENVSHARE_IMAGE=%s\n' "$1" > .release.env; }
  start() { compose up -d --wait --wait-timeout 180; }

  previous=$(sed -n 's/^ENVSHARE_IMAGE=//p' .release.env 2>/dev/null || true)
  echo "Pulling $image"
  docker pull -q "$image" >/dev/null || {
    echo "This server could not download the image. Check that its user is signed in to Docker Hub (docker login) and can see ${image%@*}."
    exit 1
  }

  # The app doesn't change the data's shape, but a snapshot costs nothing. Keep the last 20.
  if [ -n "$(compose ps -q --status running redis 2>/dev/null)" ]; then
    echo "Snapshotting Redis"
    compose exec -T redis redis-cli SAVE >/dev/null
    snapshot="backups/dump-$(date -u +%Y%m%dT%H%M%SZ).rdb"
    cp data/dump.rdb "$snapshot"
    [ -s "$snapshot" ] || { echo "The Redis snapshot is empty. Stopping before anything changes."; exit 1; }
    find backups -name 'dump-*.rdb' | sort -r | tail -n +21 | xargs rm -f
  else
    echo "Redis isn't running, so there is no snapshot to make first."
  fi

  use "$image"
  echo "Starting the new version"
  if start; then
    echo "Healthy: $image"
    # Keep this version and the one before it, so going back needs no download. Other projects' images are left alone.
    docker image ls --digests --format '{{.Repository}}@{{.Digest}}' "${image%@*}" | sort -u | while read -r old; do
      case $old in "$image" | "$previous" | *'<none>'*) ;; *) docker image rm "$old" >/dev/null 2>&1 || true ;; esac
    done
    exit 0
  fi

  echo "The new version did not become healthy. Its last log lines:"
  compose logs --tail 60 --no-log-prefix app 2>&1 || true
  if [ -z "$previous" ]; then
    echo "There is no previous version to go back to."
    compose stop app || true
    rm -f .release.env
    exit 1
  fi
  echo "Going back to $previous"
  use "$previous"
  start && echo "The previous version is running again." || echo "THE PREVIOUS VERSION DID NOT START EITHER. EnvShare is down."
  exit 1
}
main "$@" < /dev/null
