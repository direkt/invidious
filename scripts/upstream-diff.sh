#!/usr/bin/env bash
# Show upstream commits that this fork is missing, focused on paths
# where the local mods live (companion integration, shorts handling,
# player, video_playback). Run periodically to spot YouTube.js /
# InnerTube breakage fixes before they bite.
#
# Usage: scripts/upstream-diff.sh [upstream-ref]
# Default upstream ref: origin/master
#
# The fork's `origin` already points at iv-org/invidious, so no
# separate `upstream` remote is needed.

set -euo pipefail

UPSTREAM_REF="${1:-origin/master}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/.."

echo "Fetching $UPSTREAM_REF ..."
remote="${UPSTREAM_REF%%/*}"
git fetch --quiet "$remote"

# Paths we care about (roughly: anything a YouTube-side break could land in)
PATHS=(
  src/invidious/videos
  src/invidious/yt_backend
  src/invidious/routes/video_playback.cr
  src/invidious/routes/watch.cr
  src/invidious/routes/embed.cr
  src/invidious/routes/companion.cr
  src/invidious/routes/api/v1
  src/invidious/channels
  src/invidious/jsonify
  src/invidious/frontend/watch_page.cr
  assets/js/player.js
  assets/js/watch.js
  assets/js/embed.js
  videojs-dependencies.yml
  scripts/fetch-player-dependencies.cr
)

range="HEAD..$UPSTREAM_REF"
count=$(git rev-list --count "$range" -- "${PATHS[@]}")

if [[ "$count" -eq 0 ]]; then
  echo "Up to date on tracked paths."
  exit 0
fi

echo
echo "== $count upstream commit(s) touching fragile paths =="
echo "Range: $range"
echo
git log --oneline --no-decorate "$range" -- "${PATHS[@]}"

echo
echo "== Changed files (upstream side) =="
git log --name-only --pretty=format:'---%n%h %s' "$range" -- "${PATHS[@]}" \
  | sed 's/^/    /'

echo
echo "To inspect a specific commit:   git show <sha>"
echo "To diff one path end-to-end:    git diff HEAD..$UPSTREAM_REF -- <path>"
