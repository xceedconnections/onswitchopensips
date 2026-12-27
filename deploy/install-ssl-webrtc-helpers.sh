#!/usr/bin/env bash
# Install Settings → SSL and Settings → WebRTC root helpers + sudoers.
# Run as root:  sudo bash /opt/onswitchopensips-src/deploy/install-ssl-webrtc-helpers.sh
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run as root"; exit 1; }

SRC="${ONSWITCHOPENSIPS_SRC_DIR:-/opt/onswitchopensips-src}"
if [[ ! -f "$SRC/deploy/templates/ssl/onswitchopensips-ssl.sh" ]]; then
  if [[ -f /opt/onswitchopensips/current/deploy/templates/ssl/onswitchopensips-ssl.sh ]]; then
    SRC="$(readlink -f /opt/onswitchopensips/current)"
  fi
fi

SSL_SRC="$SRC/deploy/templates/ssl/onswitchopensips-ssl.sh"
RTC_SRC="$SRC/deploy/templates/webrtc/onswitchopensips-webrtc.sh"

[[ -f "$SSL_SRC" ]] || { echo "Missing $SSL_SRC — pull latest main first"; exit 1; }
[[ -f "$RTC_SRC" ]] || { echo "Missing $RTC_SRC — pull latest main first"; exit 1; }

install -m 0755 "$SSL_SRC" /usr/local/sbin/onswitchopensips-ssl
install -m 0755 "$RTC_SRC" /usr/local/sbin/onswitchopensips-webrtc

cat >/etc/sudoers.d/onswitchopensips-ssl <<'EOF'
# Onswitchopensips portal Settings → SSL and WebRTC
onswitchopensips ALL=(root) NOPASSWD: /usr/local/sbin/onswitchopensips-ssl
onswitchopensips ALL=(root) NOPASSWD: /usr/local/sbin/onswitchopensips-webrtc
EOF
chmod 0440 /etc/sudoers.d/onswitchopensips-ssl
visudo -cf /etc/sudoers.d/onswitchopensips-ssl

echo "OK: /usr/local/sbin/onswitchopensips-ssl"
echo "OK: /usr/local/sbin/onswitchopensips-webrtc"
echo "OK: sudoers onswitchopensips-ssl"
ls -la /usr/local/sbin/onswitchopensips-ssl /usr/local/sbin/onswitchopensips-webrtc

# Also refresh Settings → Restart helper when present in this SRC.
if [[ -f "$SRC/deploy/install-restart-helper.sh" ]]; then
  bash "$SRC/deploy/install-restart-helper.sh"
fi
