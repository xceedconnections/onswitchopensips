#!/usr/bin/env bash
# Pull latest Onswitchopensips UI into a new release and switch traffic.
# Usage (on the server as root):
#   curl -fsSL https://raw.githubusercontent.com/xceedconnections/onswitchopensips/main/deploy/refresh-ui.sh | sudo bash
# Or:
#   sudo bash /opt/onswitchopensips-src/deploy/refresh-ui.sh
set -euo pipefail

SRC="${ONSWITCHOPENSIPS_SRC_DIR:-/opt/onswitchopensips-src}"
OWN_OPT="${OWN_OPT:-/opt/onswitchopensips}"
OWN_VAR="${OWN_VAR:-/var/lib/onswitchopensips}"
OWN_ETC="${OWN_ETC:-/etc/onswitchopensips}"
REPO_URL="${OWN_REPO_URL:-https://github.com/xceedconnections/onswitchopensips.git}"
BRANCH="${OWN_BRANCH:-main}"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Run as root: sudo bash $0" >&2
  exit 1
fi

echo "== Onswitchopensips UI refresh =="
echo "SRC=$SRC  current=$(readlink -f "$OWN_OPT/current" 2>/dev/null || echo missing)"

if [[ ! -d "$SRC/.git" ]]; then
  echo "Cloning $REPO_URL → $SRC"
  install -d -m 0755 "$(dirname "$SRC")"
  git clone --depth 1 --branch "$BRANCH" "$REPO_URL" "$SRC"
else
  echo "Pulling $BRANCH…"
  git -C "$SRC" fetch origin "$BRANCH"
  # Hot-patches / interrupted edits must not block Version → Update now.
  # Discard local tracked + untracked files, then force onto origin/$BRANCH.
  git -C "$SRC" reset --hard HEAD >/dev/null 2>&1 || true
  git -C "$SRC" clean -fd
  git -C "$SRC" checkout -f -B "$BRANCH" "origin/$BRANCH"
  git -C "$SRC" reset --hard "origin/$BRANCH"
fi

# The bash process that started this update still has the old script in memory.
# Re-exec the pulled refresh-ui so new steps (SSL helpers, migrate order, …) run.
if [[ "${ONSWITCHOPENSIPS_REFRESH_REEXEC:-}" != "1" ]]; then
  export ONSWITCHOPENSIPS_REFRESH_REEXEC=1
  echo "Re-executing updated refresh-ui.sh…"
  exec bash "$SRC/deploy/refresh-ui.sh"
fi

test -f "$SRC/public/index.php" || { echo "FATAL: $SRC/public/index.php missing"; exit 1; }
test -f "$SRC/public/assets/css/app.css" || { echo "FATAL: $SRC/public/assets/css/app.css missing"; exit 1; }
test -f "$SRC/app/Views/layout.php" || { echo "FATAL: layout.php missing"; exit 1; }

if ! grep -q 'os-auth-page\|os-topbar\|os-brand-mark' "$SRC/app/Views/layout.php"; then
  echo "FATAL: pulled layout.php does not contain the new CRM markup — wrong commit?"
  exit 1
fi
if ! grep -q 'MISSION CONTROL\|mc-pause-banner\|Calling paused' "$SRC/app/Views/dashboard/customer.php"; then
  echo "FATAL: customer dashboard missing Mission Control / Calling paused markup — wrong commit?"
  exit 1
fi
if grep -q 'usage, balance & call quality' "$SRC/app/Views/dashboard/customer.php"; then
  echo "FATAL: old customer dashboard still present (usage, balance & call quality) — pull failed?"
  exit 1
fi

HEAD="$(git -C "$SRC" rev-parse --short HEAD)"
echo "Source OK at $HEAD (Mission Control dashboard present)"

getent passwd onswitchopensips >/dev/null 2>&1 || useradd --system --home-dir "$OWN_OPT" --shell /usr/sbin/nologin --user-group onswitchopensips
install -d -m 0755 "$OWN_OPT/releases"
install -d -m 0750 -o onswitchopensips -g onswitchopensips "$OWN_VAR/storage/cache" "$OWN_VAR/storage/uploads" "$OWN_VAR/storage/uploads/branding" 2>/dev/null || true

REL="$OWN_OPT/releases/ui-$(date -u +%Y%m%d%H%M%S)-${HEAD}"
mkdir -p "$REL"
rsync -a --delete \
  --exclude '.git/' --exclude '.github/' --exclude 'deploy/' --exclude '/docs/' --exclude 'tests/' \
  --exclude 'node_modules/' --exclude '.env' --exclude '.env.*' --exclude '*.md' \
  --exclude '/storage/' --exclude '/var/' \
  "$SRC/" "$REL/"

test -f "$REL/public/index.php"
test -f "$REL/public/assets/css/app.css"
test -f "$REL/app/Views/layout.php"
# Portal Documentation UI (must not be excluded by /docs/ markdown folder rule)
test -f "$REL/app/Views/docs/index.php" || { echo "FATAL: app/Views/docs missing from release — check rsync excludes"; exit 1; }
test -f "$REL/app/Controllers/DocsController.php" || { echo "FATAL: DocsController missing from release"; exit 1; }
rm -f "$REL/.onswitchopensips-placeholder"
ln -sfn "$OWN_VAR/storage" "$REL/storage"
chown -R root:onswitchopensips "$REL"
# 0751 on the release root: other needs +x to traverse into public (nginx runs as www-data).
# Do NOT chmod -R o= on $REL itself — that causes static asset 404s.
chmod 0751 "$REL"
find "$REL" -mindepth 1 -maxdepth 1 ! -name public ! -name storage -exec chmod -R u=rwX,g=rX,o= {} +
chmod -R u=rwX,go=rX "$REL/public"
chmod 0755 /opt/onswitchopensips /opt/onswitchopensips/releases 2>/dev/null || true
# Ensure nginx can read group-owned trees even if a future chmod tightens other.
if id www-data >/dev/null 2>&1; then
  usermod -aG onswitchopensips www-data 2>/dev/null || true
fi

# Migrate the new release BEFORE switching current and restarting PHP.
# Switching first left the portal on new code with the old schema (500: tables missing)
# and the in-flight Update request never reached its redirect.
if [[ -f "$REL/bin/migrate.php" ]]; then
  echo "Running migrations…"
  if runuser -u onswitchopensips -- env ONSWITCHOPENSIPS_ENV_FILE="${OWN_ETC}/onswitchopensips.env" php "$REL/bin/migrate.php"; then
    echo "Migrations OK"
  elif env ONSWITCHOPENSIPS_ENV_FILE="${OWN_ETC}/onswitchopensips.env" php "$REL/bin/migrate.php"; then
    echo "Migrations OK (root)"
  else
    echo "FATAL: migrations failed — leaving the current release in place" >&2
    exit 1
  fi
fi

ln -sfn "$REL" "$OWN_OPT/current"
echo "Switched current → $REL"
# Worker keeps the previous release inode until restart; CDR ingest must load the new code.
if systemctl list-unit-files onswitchopensips-worker.service >/dev/null 2>&1; then
  systemctl restart onswitchopensips-worker 2>/dev/null || systemctl start onswitchopensips-worker 2>/dev/null || true
  echo "Worker restarted on $REL"
fi

# diald is a long-lived PHP process. After current switches it must reload or
# later Disk Clean can delete the release directory it still has open.
# Restarting diald does not restart OpenSIPS or rtpengine, so live calls stay up.
if [[ -f "$SRC/deploy/bin/install-os-dial-ask" ]]; then
  bash "$SRC/deploy/bin/install-os-dial-ask" || echo "WARN: os-dial-ask install failed" >&2
fi
# A root-owned lock file blocks portal saves from publishing a new dial cache.
if [[ -e /tmp/onswitchopensips-dial-cache.lock ]]; then
  chown onswitchopensips:onswitchopensips /tmp/onswitchopensips-dial-cache.lock 2>/dev/null || true
  chmod 0666 /tmp/onswitchopensips-dial-cache.lock 2>/dev/null || true
fi
install -d -m 0775 -o onswitchopensips -g onswitchopensips /var/lib/onswitchopensips
touch /var/lib/onswitchopensips/dial-cache.lock
chown onswitchopensips:onswitchopensips /var/lib/onswitchopensips/dial-cache.lock
chmod 0666 /var/lib/onswitchopensips/dial-cache.lock
if systemctl list-unit-files onswitchopensips-diald.service >/dev/null 2>&1; then
  if [[ -f "$SRC/deploy/templates/systemd/onswitchopensips-diald.service" ]]; then
    sed -e "s#@@OWN_OPT@@#${OWN_OPT}#g" -e "s#@@OWN_ETC@@#${OWN_ETC}#g" \
      -e "s#@@OWN_VAR@@#${OWN_VAR}#g" -e "s#@@OWN_LOG@@#/var/log/onswitchopensips#g" \
      "$SRC/deploy/templates/systemd/onswitchopensips-diald.service" \
      > /etc/systemd/system/onswitchopensips-diald.service
    systemctl daemon-reload || true
  fi
  systemctl restart onswitchopensips-diald.service 2>/dev/null || systemctl start onswitchopensips-diald.service 2>/dev/null || true
  diald_ok=0
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if /usr/local/sbin/os-dial-ask PING 2>/dev/null | grep -q PONG; then
      diald_ok=1
      break
    fi
    sleep 0.3
  done
  diald_cwd="$(readlink -f "/proc/$(systemctl show -p MainPID --value onswitchopensips-diald.service)/cwd" 2>/dev/null || true)"
  echo "diald restarted on ${diald_cwd:-unknown} ping=${diald_ok}"
  if [[ "$diald_ok" != "1" ]]; then
    echo "WARN: diald did not answer PING after restart" >&2
  fi
  live_rel="$(readlink -f "$OWN_OPT/current" 2>/dev/null || true)"
  if [[ -n "$live_rel" && "$diald_cwd" != "$live_rel" ]]; then
    echo "WARN: diald cwd ${diald_cwd:-missing} is not current ${live_rel}; restarting diald again" >&2
    systemctl restart onswitchopensips-diald.service || true
    diald_cwd="$(readlink -f "/proc/$(systemctl show -p MainPID --value onswitchopensips-diald.service)/cwd" 2>/dev/null || true)"
    echo "diald cwd now ${diald_cwd:-unknown}"
  fi
fi

# Detect PHP-FPM unit (8.3 preferred)
php_fpm_unit() {
  for s in php8.3-fpm php8.2-fpm php8.1-fpm php-fpm; do
    if systemctl cat "${s}.service" >/dev/null 2>&1; then
      echo "$s"
      return 0
    fi
  done
  echo "php8.3-fpm"
}
PHP_FPM_SVC="$(php_fpm_unit)"

# Keep nginx document root on /opt/onswitchopensips/current/public
NGINX_CONF="/etc/nginx/sites-available/onswitchopensips.conf"
if [[ -f "$NGINX_CONF" ]]; then
  if grep -qE 'root .+/public;' "$NGINX_CONF"; then
    sed -i -E 's#root[[:space:]]+[^;]+/public;#root /opt/onswitchopensips/current/public;#g' "$NGINX_CONF"
    echo "Nginx root → /opt/onswitchopensips/current/public"
  fi
  if nginx -t; then
    systemctl reload nginx || systemctl restart nginx || true
  else
    echo "WARN: nginx -t failed — leaving nginx running; fix config then: systemctl reload nginx" >&2
  fi
else
  echo "WARN: $NGINX_CONF missing — skip nginx rewrite"
fi

# PHP-FPM is restarted after this script exits. Restarting it here kills the
# portal request before it can redirect the admin back to /settings/version.

# Persist APP_SRC
if [[ -f "$OWN_ETC/install.conf" ]]; then
  grep -v '^APP_SRC=' "$OWN_ETC/install.conf" > /tmp/onswitchopensips-ic.$$ || true
  echo "APP_SRC=$SRC" >> /tmp/onswitchopensips-ic.$$
  mv /tmp/onswitchopensips-ic.$$ "$OWN_ETC/install.conf"
fi

# Keep fail2ban helper + SIP/portal jails in sync
if [[ -f "$SRC/deploy/templates/fail2ban/onswitchopensips-fail2ban.sh" ]]; then
  install -m 0755 "$SRC/deploy/templates/fail2ban/onswitchopensips-fail2ban.sh" /usr/local/sbin/onswitchopensips-fail2ban
  if [[ -f "$SRC/deploy/templates/fail2ban/onswitchopensips-fail2ban.sudoers" ]]; then
    install -m 0440 "$SRC/deploy/templates/fail2ban/onswitchopensips-fail2ban.sudoers" /etc/sudoers.d/onswitchopensips-fail2ban
    visudo -cf /etc/sudoers.d/onswitchopensips-fail2ban >/dev/null 2>&1 || true
  fi
fi
# IP-based SIP peer firewall (firewalld or ufw)
if [[ -f "$SRC/deploy/templates/firewall/onswitchopensips-sip-peer-fw.sh" ]]; then
  install -m 0755 "$SRC/deploy/templates/firewall/onswitchopensips-sip-peer-fw.sh" /usr/local/sbin/onswitchopensips-sip-peer-fw
  if [[ -f "$SRC/deploy/templates/firewall/onswitchopensips-sip-peer-fw.sudoers" ]]; then
    install -m 0440 "$SRC/deploy/templates/firewall/onswitchopensips-sip-peer-fw.sudoers" /etc/sudoers.d/onswitchopensips-sip-peer-fw
    visudo -cf /etc/sudoers.d/onswitchopensips-sip-peer-fw >/dev/null 2>&1 || true
  fi
  mkdir -p /var/lib/onswitchopensips/sip-peer-fw
  chmod 0750 /var/lib/onswitchopensips/sip-peer-fw 2>/dev/null || true
fi
# ASR cool-down temporary SIP IP denies (drop INVITE flood before OpenSIPS)
if [[ -f "$SRC/deploy/templates/firewall/onswitchopensips-asr-fw.sh" ]]; then
  install -m 0755 "$SRC/deploy/templates/firewall/onswitchopensips-asr-fw.sh" /usr/local/sbin/onswitchopensips-asr-fw
  if [[ -f "$SRC/deploy/templates/firewall/onswitchopensips-asr-fw.sudoers" ]]; then
    install -m 0440 "$SRC/deploy/templates/firewall/onswitchopensips-asr-fw.sudoers" /etc/sudoers.d/onswitchopensips-asr-fw
    visudo -cf /etc/sudoers.d/onswitchopensips-asr-fw >/dev/null 2>&1 || true
  fi
  mkdir -p /var/lib/onswitchopensips/asr-fw
  chmod 0750 /var/lib/onswitchopensips/asr-fw 2>/dev/null || true
fi
# ASR cool-down cron exists only while the portal switch is on.
ASR_ON=0
if [[ -f /opt/onswitchopensips/current/app/bootstrap.php ]]; then
  ASR_ON="$(runuser -u onswitchopensips -- env ONSWITCHOPENSIPS_ENV_FILE="${OWN_ETC}/onswitchopensips.env" php -r '
    require "/opt/onswitchopensips/current/app/bootstrap.php";
    $cfg = (new Onswitchopensips\Services\Dial\AsrCooldownService(Onswitchopensips\App::db()))->config();
    echo !empty($cfg["enabled"]) ? "1" : "0";
  ' 2>/dev/null || true)"
fi
if [[ "$ASR_ON" == "1" ]]; then
  cat >/etc/cron.d/onswitchopensips-asr-cooldown <<'EOF'
# ASR cool-down: expire blocks and score the lookback window. Removed when the feature is off.
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
* * * * * root env ONSWITCHOPENSIPS_ENV_FILE=/etc/onswitchopensips/onswitchopensips.env /usr/bin/php /opt/onswitchopensips/current/bin/asr-cooldown-expire.php >>/var/log/onswitchopensips/asr-cooldown.log 2>&1
EOF
  chmod 0644 /etc/cron.d/onswitchopensips-asr-cooldown
elif [[ "$ASR_ON" == "0" ]]; then
  rm -f /etc/cron.d/onswitchopensips-asr-cooldown
fi

# Portal “Version → Update now” (helper + sudoers, always refresh)
if [[ -f "$SRC/deploy/install-update-helper.sh" ]]; then
  bash "$SRC/deploy/install-update-helper.sh" >/dev/null 2>&1 || true
elif [[ -f "$SRC/deploy/templates/update/onswitchopensips-update.sh" ]]; then
  install -m 0755 "$SRC/deploy/templates/update/onswitchopensips-update.sh" /usr/local/sbin/onswitchopensips-update
  if [[ -f "$SRC/deploy/templates/update/onswitchopensips-update.sudoers" ]]; then
    install -m 0440 "$SRC/deploy/templates/update/onswitchopensips-update.sudoers" /etc/sudoers.d/onswitchopensips-update
    visudo -cf /etc/sudoers.d/onswitchopensips-update >/dev/null 2>&1 || true
  fi
fi
if [[ -f "$SRC/deploy/install-ssl-webrtc-helpers.sh" ]]; then
  bash "$SRC/deploy/install-ssl-webrtc-helpers.sh" >/dev/null 2>&1 || true
fi
if [[ -f "$SRC/deploy/install-disk-clean-helper.sh" ]]; then
  bash "$SRC/deploy/install-disk-clean-helper.sh" >/dev/null 2>&1 || true
fi
if [[ -f "$SRC/deploy/install-backup-helper.sh" ]]; then
  bash "$SRC/deploy/install-backup-helper.sh" >/dev/null 2>&1 || true
fi
if [[ -f "$SRC/deploy/install-system-tools-helper.sh" ]]; then
  bash "$SRC/deploy/install-system-tools-helper.sh" >/dev/null 2>&1 || true
fi
if [[ -f "$SRC/deploy/templates/fail2ban/onswitchopensips-portal.conf" ]]; then
  install -m 0644 "$SRC/deploy/templates/fail2ban/onswitchopensips-portal.conf" /etc/fail2ban/filter.d/onswitchopensips-portal.conf
fi
if [[ -f "$SRC/deploy/templates/fail2ban/opensips-auth.conf" ]]; then
  install -m 0644 "$SRC/deploy/templates/fail2ban/opensips-auth.conf" /etc/fail2ban/filter.d/opensips-auth.conf
fi
if [[ -f "$SRC/deploy/templates/rsyslog-opensips-auth.conf" ]]; then
  install -d -m 0755 /var/log/opensips
  touch /var/log/opensips/auth.log
  chown syslog:opensips /var/log/opensips/auth.log 2>/dev/null || true
  chmod 0640 /var/log/opensips/auth.log || true
  install -m 0644 "$SRC/deploy/templates/rsyslog-opensips-auth.conf" /etc/rsyslog.d/30-opensips-auth.conf
  systemctl reload rsyslog 2>/dev/null || systemctl restart rsyslog 2>/dev/null || true
fi
if [[ -f "$SRC/deploy/templates/fail2ban/onswitchopensips-portal.local" && ! -f /etc/fail2ban/jail.d/onswitchopensips-portal.local ]]; then
  install -m 0644 "$SRC/deploy/templates/fail2ban/onswitchopensips-portal.local" /etc/fail2ban/jail.d/onswitchopensips-portal.local
fi
cat >/etc/cron.d/onswitchopensips-sip-firewall <<'EOF'
# Keep the SIP ban list on OpenSIPS auth failures, and never ban this host or a carrier trunk.
*/10 * * * * root /usr/local/sbin/onswitchopensips-fail2ban ensure-sip >/dev/null 2>&1
# Re-apply SIP:5060 lock + peer/trunk/REGISTER allows
* * * * * root /usr/bin/php /opt/onswitchopensips/current/bin/ensure-sip-firewall-mode.php >/dev/null 2>&1
EOF
chmod 0644 /etc/cron.d/onswitchopensips-sip-firewall

# DID monthly rent. Setup is charged at purchase; this takes the monthly fee on next_billing_at.
cat >/etc/cron.d/onswitchopensips-did-monthly <<'EOF'
# Charge due DID monthly rent from the customer balance.
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
15 2 * * * onswitchopensips env ONSWITCHOPENSIPS_ENV_FILE=/etc/onswitchopensips/onswitchopensips.env /usr/bin/php /opt/onswitchopensips/current/bin/did_monthly.php >>/var/log/onswitchopensips/did-monthly.log 2>&1
EOF
chmod 0644 /etc/cron.d/onswitchopensips-did-monthly

# Magnus-style CDR report summaries — interval from System Tools → Cron (default 5 min).
# Prefer helper so a previously saved INTERVAL_MIN is preserved across Update.
if [[ -x /usr/local/sbin/onswitchopensips-system-tools ]]; then
  mins="$(grep -E '^INTERVAL_MIN=' /etc/onswitchopensips/report-rollup.conf 2>/dev/null | head -1 | cut -d= -f2- | tr -d '[:space:]' || true)"
  case "$mins" in 5|10|15|60|120|360|720) ;; *) mins=5 ;; esac
  /usr/local/sbin/onswitchopensips-system-tools cron-set-report "$mins" >/dev/null 2>&1 || true
elif [[ -f /opt/onswitchopensips-src/deploy/templates/system-tools/onswitchopensips-system-tools.sh ]]; then
  # Helper not installed yet — write default 5-min cron until Settings → Cron saves another interval.
  cat >/etc/cron.d/onswitchopensips-report-rollup <<'EOF'
# Managed by Onswitchopensips (default). Change under Settings → System Tools → Cron.
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
*/5 * * * * onswitchopensips /usr/bin/php /opt/onswitchopensips/current/bin/rollup_reports.php >>/var/log/onswitchopensips/rollup.log 2>&1
EOF
  chmod 0644 /etc/cron.d/onswitchopensips-report-rollup
fi
# Ensure scheduler can see bin/console (ConditionPathExists) after this deploy.
systemctl reset-failed onswitchopensips-scheduler.timer 2>/dev/null || true
systemctl enable --now onswitchopensips-scheduler.timer 2>/dev/null || true
# One-shot backfill after deploy (safe: skips already-frozen / locked days)
if [[ -f /opt/onswitchopensips/current/bin/rollup_reports.php ]]; then
  sudo -u onswitchopensips /usr/bin/php /opt/onswitchopensips/current/bin/rollup_reports.php >>/var/log/onswitchopensips/rollup.log 2>&1 || true
fi
if [[ -x /usr/local/sbin/onswitchopensips-fail2ban ]]; then
  /usr/local/sbin/onswitchopensips-fail2ban ensure-sip || echo "WARN: sip jail ensure failed" >&2
fi
if [[ -f /etc/fail2ban/filter.d/opensips-auth.conf ]]; then
  systemctl reload fail2ban 2>/dev/null || systemctl restart fail2ban 2>/dev/null || true
fi
if [[ -x /usr/local/sbin/onswitchopensips-sip-peer-fw ]]; then
  /usr/bin/php /opt/onswitchopensips/current/bin/ensure-sip-firewall-mode.php 2>/dev/null \
    || /usr/bin/php /opt/onswitchopensips-src/bin/ensure-sip-firewall-mode.php 2>/dev/null \
    || echo "WARN: sip firewall mode ensure deferred until app release" >&2
fi

echo
echo "== Verify =="
echo "layout markers: $(grep -c 'os-auth-page\|os-topbar\|os-brand-mark' "$OWN_OPT/current/app/Views/layout.php" || true)"
echo "mission-control: $(grep -c 'MISSION CONTROL\|mc-pause-banner' "$OWN_OPT/current/app/Views/dashboard/customer.php" || true)"
echo "mc-css: $(grep -c 'mc-pause-banner\|mc-low-banner' "$OWN_OPT/current/public/assets/css/app.css" || true)"
echo "css bytes: $(wc -c < "$OWN_OPT/current/public/assets/css/app.css")"
ls -la "$OWN_OPT/current/public/assets/css/app.css" "$OWN_OPT/current/public/assets/js/app.js"
if ! grep -q 'MISSION CONTROL\|mc-pause-banner' "$OWN_OPT/current/app/Views/dashboard/customer.php"; then
  echo "FATAL: deployed current/ still has old customer dashboard" >&2
  exit 1
fi

# Recordings dir: onswitchopensips + rtpengine (or opensips) can write; portal can read.
REC_DIR="${RECORDINGS_DIR:-/var/lib/onswitchopensips/recordings}"
install -d -m 2770 -o onswitchopensips -g onswitchopensips "$REC_DIR" 2>/dev/null || true
if getent group rtpengine >/dev/null 2>&1; then
  chown onswitchopensips:rtpengine "$REC_DIR" 2>/dev/null || true
  chmod 2770 "$REC_DIR" 2>/dev/null || true
fi
if [[ -f "$SRC/deploy/fix-invite-unauth-cdr.sh" && -f /etc/opensips/opensips.cfg ]]; then
  bash "$SRC/deploy/fix-invite-unauth-cdr.sh" || echo "WARN: unauthorized INVITE ACC patch failed" >&2
fi
if [[ -f "$SRC/deploy/fix-trunk-sip-compat.sh" && -f /etc/opensips/opensips.cfg ]]; then
  bash "$SRC/deploy/fix-trunk-sip-compat.sh" || echo "WARN: trunk SIP compatibility patch failed" >&2
fi
if [[ -f "$SRC/deploy/fix-stir-outbound.sh" && -f /etc/opensips/opensips.cfg ]]; then
  bash "$SRC/deploy/fix-stir-outbound.sh" || echo "WARN: STIR outbound patch failed" >&2
fi
if [[ -f /etc/opensips/opensips.cfg ]] && ! grep -q 'route\[apply_stir_identity\]' /etc/opensips/opensips.cfg; then
  echo "WARN: live OpenSIPS config is missing apply_stir_identity" >&2
elif systemctl is-active --quiet opensips && grep -q 'route\[apply_stir_identity\]' /etc/opensips/opensips.cfg; then
  cfg_mtime="$(stat -c %Y /etc/opensips/opensips.cfg 2>/dev/null || echo 0)"
  started="$(systemctl show -p ActiveEnterTimestamp --value opensips 2>/dev/null || true)"
  started_epoch="$(date -d "$started" +%s 2>/dev/null || echo 0)"
  if [[ "$started_epoch" -ge "$cfg_mtime" && "$cfg_mtime" != "0" ]]; then
    echo "OpenSIPS already running with the STIR route"
  else
    live_dlgs="$(opensips-cli -x mi dlg_list 2>/dev/null | grep -c '"callid"' || true)"
    if [[ "${live_dlgs:-0}" == "0" ]]; then
      systemctl restart opensips || echo "WARN: opensips restart failed" >&2
      echo "OpenSIPS restarted to load STIR route (no live dialogs)"
    else
      echo "OpenSIPS STIR route is on disk; restart deferred while dialogs=${live_dlgs}"
    fi
  fi
fi
if [[ -f "$OWN_OPT/current/bin/dial_cache.php" ]]; then
  runuser -u onswitchopensips -- env ONSWITCHOPENSIPS_ENV_FILE="${OWN_ETC}/onswitchopensips.env" \
    php "$OWN_OPT/current/bin/dial_cache.php" --rebuild || echo "WARN: dial cache rebuild failed" >&2
fi
if systemctl is-active --quiet opensips; then
  echo "OpenSIPS: active"
else
  echo "WARN: opensips service is not active" >&2
fi

# Final service health (after helpers / migrations).
# Delay the PHP restart so the Update request can redirect to /settings/version first.
echo "Scheduling ${PHP_FPM_SVC} restart in 5s…"
if command -v systemd-run >/dev/null 2>&1 && systemd-run --on-active=5s --unit="onswitchopensips-fpm-restart-$$" --collect /bin/systemctl restart "$PHP_FPM_SVC"; then
  echo "PHP-FPM restart queued"
else
  nohup /bin/bash -c "sleep 5; systemctl restart $(printf '%q' "$PHP_FPM_SVC") || systemctl restart php8.3-fpm || true" >/tmp/onswitchopensips-fpm-restart.log 2>&1 &
  disown || true
  echo "PHP-FPM restart queued (background)"
fi
systemctl reload nginx 2>/dev/null || true

DOMAIN="$(grep -E '^ONSWITCHOPENSIPS_DOMAIN=' "$OWN_ETC/install.conf" 2>/dev/null | cut -d= -f2- || true)"
DOMAIN="${DOMAIN:-voip.xceedconnections.com}"
echo
echo "Hard-refresh the browser (Ctrl+Shift+R)."
echo "Checks:"
echo "  curl -k -I https://${DOMAIN}/assets/css/app.css"
echo "  curl -k -s https://${DOMAIN}/login | grep -E 'os-auth-page|bootstrap-icons|os-brand-mark'"
echo "  systemctl is-active nginx ${PHP_FPM_SVC}"
echo "Done ($HEAD)."
if ! systemctl is-active --quiet nginx || { ! systemctl is-active --quiet "$PHP_FPM_SVC" 2>/dev/null && ! systemctl is-active --quiet php8.3-fpm 2>/dev/null; }; then
  echo "WARN: services unhealthy — run: sudo bash $SRC/deploy/fix-portal-502.sh" >&2
fi
