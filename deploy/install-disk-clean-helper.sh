#!/usr/bin/env bash
# Install Settings → Disk Clean root helper + sudoers.
# Run as root:  sudo bash /opt/onswitchopensips-src/deploy/install-disk-clean-helper.sh
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run as root"; exit 1; }

SRC="${ONSWITCHOPENSIPS_SRC_DIR:-/opt/onswitchopensips-src}"
if [[ ! -f "$SRC/deploy/templates/diskclean/onswitchopensips-disk-clean.sh" ]]; then
  if [[ -f /opt/onswitchopensips/current/deploy/templates/diskclean/onswitchopensips-disk-clean.sh ]]; then
    SRC="$(readlink -f /opt/onswitchopensips/current)"
  fi
fi

CLEAN_SRC="$SRC/deploy/templates/diskclean/onswitchopensips-disk-clean.sh"
[[ -f "$CLEAN_SRC" ]] || { echo "Missing $CLEAN_SRC — pull latest main first"; exit 1; }

install -m 0755 "$CLEAN_SRC" /usr/local/sbin/onswitchopensips-disk-clean

cat >/etc/sudoers.d/onswitchopensips-disk-clean <<'EOF'
# Onswitchopensips portal Settings → Disk Clean
onswitchopensips ALL=(root) NOPASSWD: /usr/local/sbin/onswitchopensips-disk-clean
EOF
chmod 0440 /etc/sudoers.d/onswitchopensips-disk-clean
visudo -cf /etc/sudoers.d/onswitchopensips-disk-clean

echo "OK: /usr/local/sbin/onswitchopensips-disk-clean"
echo "OK: sudoers onswitchopensips-disk-clean"
ls -la /usr/local/sbin/onswitchopensips-disk-clean
echo "Test: sudo -u onswitchopensips sudo -n /usr/local/sbin/onswitchopensips-disk-clean status"
