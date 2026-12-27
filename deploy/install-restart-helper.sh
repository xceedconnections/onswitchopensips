#!/usr/bin/env bash
# Install Settings → Restart helper + sudoers.
# Run as root:  sudo bash /opt/onswitchopensips-src/deploy/install-restart-helper.sh
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run as root"; exit 1; }

SRC="${ONSWITCHOPENSIPS_SRC_DIR:-/opt/onswitchopensips-src}"
if [[ ! -f "$SRC/deploy/templates/restart/onswitchopensips-restart.sh" ]]; then
  if [[ -f /opt/onswitchopensips/current/deploy/templates/restart/onswitchopensips-restart.sh ]]; then
    SRC="$(readlink -f /opt/onswitchopensips/current)"
  fi
fi

HELPER_SRC="$SRC/deploy/templates/restart/onswitchopensips-restart.sh"
SUDOERS_SRC="$SRC/deploy/templates/restart/onswitchopensips-restart.sudoers"

[[ -f "$HELPER_SRC" ]] || { echo "Missing $HELPER_SRC — pull latest main first"; exit 1; }

install -m 0755 "$HELPER_SRC" /usr/local/sbin/onswitchopensips-restart

if [[ -f "$SUDOERS_SRC" ]]; then
  install -m 0440 "$SUDOERS_SRC" /etc/sudoers.d/onswitchopensips-restart
else
  cat >/etc/sudoers.d/onswitchopensips-restart <<'EOF'
# Onswitchopensips portal Settings → Restart
onswitchopensips ALL=(root) NOPASSWD: /usr/local/sbin/onswitchopensips-restart
EOF
  chmod 0440 /etc/sudoers.d/onswitchopensips-restart
fi
visudo -cf /etc/sudoers.d/onswitchopensips-restart

echo "OK: /usr/local/sbin/onswitchopensips-restart"
echo "OK: sudoers onswitchopensips-restart"
echo "Test: sudo -u onswitchopensips sudo -n /usr/local/sbin/onswitchopensips-restart status"
ls -la /usr/local/sbin/onswitchopensips-restart
