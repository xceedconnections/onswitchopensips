#!/usr/bin/env bash
# Install Settings → System Tools helper + sudoers.
# Run as root:  sudo bash /opt/onswitchopensips-src/deploy/install-system-tools-helper.sh
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run as root"; exit 1; }

SRC="${ONSWITCHOPENSIPS_SRC_DIR:-/opt/onswitchopensips-src}"
if [[ ! -f "$SRC/deploy/templates/system-tools/onswitchopensips-system-tools.sh" ]]; then
  if [[ -f /opt/onswitchopensips/current/deploy/templates/system-tools/onswitchopensips-system-tools.sh ]]; then
    SRC="$(readlink -f /opt/onswitchopensips/current)"
  fi
fi

HELPER_SRC="$SRC/deploy/templates/system-tools/onswitchopensips-system-tools.sh"
[[ -f "$HELPER_SRC" ]] || { echo "Missing $HELPER_SRC — pull latest main first"; exit 1; }

# Strip CRLF from Windows checkouts
tr -d '\r' <"$HELPER_SRC" >/usr/local/sbin/onswitchopensips-system-tools
chmod 0755 /usr/local/sbin/onswitchopensips-system-tools

cat >/etc/sudoers.d/onswitchopensips-system-tools <<'EOF'
# Onswitchopensips portal Settings → System Tools
onswitchopensips ALL=(root) NOPASSWD: /usr/local/sbin/onswitchopensips-system-tools
EOF
chmod 0440 /etc/sudoers.d/onswitchopensips-system-tools
visudo -cf /etc/sudoers.d/onswitchopensips-system-tools

echo "OK: /usr/local/sbin/onswitchopensips-system-tools"
echo "OK: sudoers onswitchopensips-system-tools"
echo "Test: sudo -u onswitchopensips sudo -n /usr/local/sbin/onswitchopensips-system-tools status"
