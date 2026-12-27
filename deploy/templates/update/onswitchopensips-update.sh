#!/usr/bin/env bash
# Privileged Onswitchopensips update (pull GitHub main + refresh-ui). Run via sudo as onswitchopensips.
set -euo pipefail
SRC="${ONSWITCHOPENSIPS_SRC_DIR:-/opt/onswitchopensips-src}"
SCRIPT="$SRC/deploy/refresh-ui.sh"
if [[ ! -f "$SCRIPT" ]]; then
  echo "ERR: refresh-ui.sh missing at $SCRIPT" >&2
  exit 1
fi
exec bash "$SCRIPT"
