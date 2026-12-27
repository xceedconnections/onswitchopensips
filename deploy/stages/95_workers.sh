#!/usr/bin/env bash
# Stage 95 - systemd units for workers / scheduler / backups, log rotation, backup tool.
# Units guard themselves with ConditionPathExists, so they are harmless until the application ships
# bin/worker.php and bin/console.
set -Eeuo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/common.sh"
stage_init "95_workers"

ensure_base_layout
export OWN_OPT OWN_ETC OWN_VAR OWN_LOG

# Stage 90 must have switched `current` off the nginx bootstrap placeholder.
_cur="$(readlink -f "${OWN_OPT}/current" 2>/dev/null || true)"
if [[ -z "${_cur}" || "${_cur}" == "${OWN_OPT}/bootstrap" ]] \
  || [[ -f "${OWN_OPT}/current/.onswitchopensips-placeholder" ]] \
  || [[ -f "${_cur}/.onswitchopensips-placeholder" ]] \
  || grep -ql 'application not deployed yet' "${OWN_OPT}/current/public/index.php" 2>/dev/null; then
  die "Application still on bootstrap placeholder (portal shows 'Onswitchopensips: application not deployed yet'). Deploy the app first: sudo ${DEPLOY_DIR}/install.sh --from 90"
fi
[[ -f "${OWN_OPT}/current/public/index.php" ]] \
  || die "Missing ${OWN_OPT}/current/public/index.php — run: sudo ${DEPLOY_DIR}/install.sh --from 90"

# --- backup tool (Settings → Backup SQL dumps) + optional encrypted host tool ---
install -d -m 0755 /usr/local/sbin
PORTAL_BACKUP="${TEMPLATE_DIR}/backup/onswitchopensips-backup.sh"
if [[ -f "$PORTAL_BACKUP" ]]; then
  if ! cmp -s "$PORTAL_BACKUP" /usr/local/sbin/onswitchopensips-backup 2>/dev/null; then
    install -m 0755 -o root -g root "$PORTAL_BACKUP" /usr/local/sbin/onswitchopensips-backup
    note_change "installed /usr/local/sbin/onswitchopensips-backup (Settings → Backup)"
  fi
  cat >/etc/sudoers.d/onswitchopensips-backup <<'EOF'
# Onswitchopensips portal Settings → Backup/Restore
onswitchopensips ALL=(root) NOPASSWD: /usr/local/sbin/onswitchopensips-backup
EOF
  chmod 0440 /etc/sudoers.d/onswitchopensips-backup
  visudo -cf /etc/sudoers.d/onswitchopensips-backup >/dev/null
  install -d -o onswitchopensips -g onswitchopensips -m 0750 /var/lib/onswitchopensips/backups
fi
# Encrypted full-host archive (manual / off-site). Not the daily Settings timer target.
if [[ -f "${DEPLOY_DIR}/bin/onswitchopensips-backup" ]]; then
  if ! cmp -s "${DEPLOY_DIR}/bin/onswitchopensips-backup" /usr/local/sbin/onswitchopensips-host-backup 2>/dev/null; then
    install -m 0750 -o root -g root "${DEPLOY_DIR}/bin/onswitchopensips-backup" /usr/local/sbin/onswitchopensips-host-backup
    note_change "installed /usr/local/sbin/onswitchopensips-host-backup"
  fi
fi
ensure_secret backup_passphrase 64 >/dev/null
if [[ ! -f "${OWN_ETC}/backup.conf" ]]; then
  cat >"${OWN_ETC}/backup.conf" <<'EOF'
# onswitchopensips-host-backup settings (KEY=VALUE). See docs/BACKUP.md
BACKUP_DIR=/var/backups/onswitchopensips
RETENTION_DAYS=14
#BACKUP_RSYNC_TARGET=backup@offsite.example.com:/srv/backups/onswitchopensips
#BACKUP_INCLUDE_RECORDINGS=0
EOF
  chown root:root "${OWN_ETC}/backup.conf"; chmod 0600 "${OWN_ETC}/backup.conf"
  note_change "wrote ${OWN_ETC}/backup.conf"
fi

# --- hardware auto-tune (CPU/RAM → FPM/MySQL/nginx/OpenSIPS/diald) ----------
install -d -m 0755 /usr/local/sbin /var/lib/onswitchopensips
if ! cmp -s "${DEPLOY_DIR}/bin/onswitchopensips-autotune" /usr/local/sbin/onswitchopensips-autotune 2>/dev/null; then
  install -m 0755 -o root -g root "${DEPLOY_DIR}/bin/onswitchopensips-autotune" /usr/local/sbin/onswitchopensips-autotune
  note_change "installed /usr/local/sbin/onswitchopensips-autotune"
fi
# Native os-dial-ask (C) for OpenSIPS exec hot path — bash fallback if no gcc
if [[ -x "${DEPLOY_DIR}/bin/install-os-dial-ask" ]]; then
  bash "${DEPLOY_DIR}/bin/install-os-dial-ask" || log_warn "install-os-dial-ask failed"
elif [[ -x "${DEPLOY_DIR}/deploy/bin/install-os-dial-ask" ]]; then
  bash "${DEPLOY_DIR}/deploy/bin/install-os-dial-ask" || log_warn "install-os-dial-ask failed"
fi

# --- systemd units ----------------------------------------------------------
units_changed=0
for u in onswitchopensips-worker.service onswitchopensips-scheduler.service onswitchopensips-scheduler.timer \
         onswitchopensips-backup.service onswitchopensips-backup.timer \
         onswitchopensips-autotune.service onswitchopensips-autotune-live.service onswitchopensips-autotune.timer \
         onswitchopensips-diald.service; do
  render_template "${TEMPLATE_DIR}/systemd/${u}" "/etc/systemd/system/${u}" 0644 root root
  [[ "${RENDER_CHANGED}" == "1" ]] && units_changed=1
done
(( units_changed )) && daemon_reload || true

# --- logrotate --------------------------------------------------------------
render_template "${TEMPLATE_DIR}/logrotate-onswitchopensips.tpl" /etc/logrotate.d/onswitchopensips 0644 root root

# --- enable -----------------------------------------------------------------
systemctl enable onswitchopensips-worker.service >/dev/null 2>&1 || true
if [[ -f "${OWN_OPT}/current/bin/worker.php" ]]; then
  svc_apply onswitchopensips-worker "${units_changed}"
else
  log_info "bin/worker.php not deployed yet: onswitchopensips-worker enabled but dormant (ConditionPathExists)"
fi
systemctl enable onswitchopensips-diald.service >/dev/null 2>&1 || true
if [[ -f "${OWN_OPT}/current/bin/diald.php" ]]; then
  svc_apply onswitchopensips-diald "${units_changed}"
else
  log_info "bin/diald.php not deployed yet: onswitchopensips-diald enabled but dormant (ConditionPathExists)"
fi
for t in onswitchopensips-scheduler.timer onswitchopensips-backup.timer onswitchopensips-autotune.timer; do
  systemctl enable "$t" >/dev/null 2>&1 || die "could not enable ${t}"
  # restart (not only start) so a re-render of the unit file takes effect immediately
  systemctl restart "$t" >/dev/null 2>&1 || systemctl start "$t" >/dev/null 2>&1 || {
    systemctl status "$t" --no-pager -l >&2 || true
    die "could not start ${t}"
  }
  if ! systemctl is-active --quiet "$t"; then
    systemctl status "$t" --no-pager -l >&2 || true
    die "${t} is still inactive after enable/start"
  fi
  log_ok "${t} enabled and active"
done
systemctl enable onswitchopensips-autotune.service >/dev/null 2>&1 || true
# Apply once now so a fresh install / update picks up current hardware immediately
if [[ -x /usr/local/sbin/onswitchopensips-autotune ]]; then
  /usr/local/sbin/onswitchopensips-autotune --live || log_warn "onswitchopensips-autotune returned non-zero"
fi

log_ok "Workers/timers installed. Backup passphrase: $(secret_path backup_passphrase) (copy it offline!)"
log_ok "Hardware auto-tune enabled (boot + hourly). Resize CPU/RAM → higher CPS/CC without portal changes."
