#!/usr/bin/env bash
# Install Settings → Backup/Restore helper + sudoers + daily noon (Asia/Karachi) timer.
# Run as root:  sudo bash /opt/onswitchopensips-src/deploy/install-backup-helper.sh
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run as root"; exit 1; }

SRC="${ONSWITCHOPENSIPS_SRC_DIR:-/opt/onswitchopensips-src}"
if [[ ! -f "$SRC/deploy/templates/backup/onswitchopensips-backup.sh" ]]; then
  if [[ -f /opt/onswitchopensips/current/deploy/templates/backup/onswitchopensips-backup.sh ]]; then
    SRC="$(readlink -f /opt/onswitchopensips/current)"
  fi
fi

HELPER_SRC="$SRC/deploy/templates/backup/onswitchopensips-backup.sh"
SVC_SRC="$SRC/deploy/templates/systemd/onswitchopensips-backup.service"
TIMER_SRC="$SRC/deploy/templates/systemd/onswitchopensips-backup.timer"
OWN_LOG="${OWN_LOG:-/var/log/onswitchopensips}"

[[ -f "$HELPER_SRC" ]] || { echo "Missing $HELPER_SRC — pull latest main first"; exit 1; }

install -m 0755 "$HELPER_SRC" /usr/local/sbin/onswitchopensips-backup

# Always write sudoers without CRLF (Windows checkouts break visudo).
cat >/etc/sudoers.d/onswitchopensips-backup <<'EOF'
# Onswitchopensips portal Settings → Backup/Restore
onswitchopensips ALL=(root) NOPASSWD: /usr/local/sbin/onswitchopensips-backup
EOF
chmod 0440 /etc/sudoers.d/onswitchopensips-backup
visudo -cf /etc/sudoers.d/onswitchopensips-backup

install -d -o onswitchopensips -g onswitchopensips -m 0750 /var/lib/onswitchopensips/backups
install -d -m 0755 "$OWN_LOG"

# Persist dir across reboot
cat >/etc/tmpfiles.d/onswitchopensips-backups.conf <<'EOF'
d /var/lib/onswitchopensips 0755 onswitchopensips onswitchopensips -
d /var/lib/onswitchopensips/backups 0750 onswitchopensips onswitchopensips -
EOF
systemd-tmpfiles --create /etc/tmpfiles.d/onswitchopensips-backups.conf >/dev/null 2>&1 || true

# Daily 12:00 Asia/Karachi → same create as Settings → Backup
if [[ -f "$SVC_SRC" && -f "$TIMER_SRC" ]]; then
  # Replace @@OWN_LOG@@ the same way stage templates do.
  sed "s|@@OWN_LOG@@|${OWN_LOG}|g" "$SVC_SRC" >/etc/systemd/system/onswitchopensips-backup.service
  install -m 0644 "$TIMER_SRC" /etc/systemd/system/onswitchopensips-backup.timer
  systemctl daemon-reload
  systemctl enable --now onswitchopensips-backup.timer
  echo "OK: onswitchopensips-backup.timer (daily 12:00 Asia/Karachi)"
  systemctl list-timers onswitchopensips-backup.timer --no-pager || true
else
  echo "WARN: systemd unit templates missing — timer not installed"
fi

# Persist 1-day binlog expire across MySQL restarts (template default; daily purge also runs after backup).
CNF=/etc/mysql/mysql.conf.d/99-onswitchopensips.cnf
if [[ -f "$CNF" ]] && grep -q 'binlog_expire_logs_seconds' "$CNF"; then
  sed -i 's/^binlog_expire_logs_seconds[[:space:]]*=.*/binlog_expire_logs_seconds = 86400/' "$CNF"
  echo "OK: $CNF binlog_expire_logs_seconds=86400"
fi
mysql -e "SET GLOBAL binlog_expire_logs_seconds=86400;" >/dev/null 2>&1 || true

echo "OK: /usr/local/sbin/onswitchopensips-backup"
echo "OK: sudoers onswitchopensips-backup"
echo "OK: /var/lib/onswitchopensips/backups"
echo "Test: sudo -u onswitchopensips sudo -n /usr/local/sbin/onswitchopensips-backup status"
ls -la /usr/local/sbin/onswitchopensips-backup
