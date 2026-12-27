#!/usr/bin/env bash
# Force a real portal release over the nginx bootstrap placeholder.
# Use when stage 90 failed and https://… still shows "Onswitchopensips: application not deployed yet".
#
#   sudo bash /opt/onswitchopensips-src/deploy/force-portal-deploy.sh
set -Eeuo pipefail
SRC="${ONSWITCHOPENSIPS_SRC_DIR:-/opt/onswitchopensips-src}"
[[ -f "${SRC}/deploy/install.sh" ]] || SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$SRC"
if [[ -d .git ]]; then
  echo "Pulling latest main…"
  git fetch --depth 1 origin main
  git reset --hard FETCH_HEAD
fi
export ONSWITCHOPENSIPS_SELF_UPDATE=0
exec bash "${SRC}/deploy/install.sh" --from 90 --yes --non-interactive
