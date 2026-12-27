#!/usr/bin/env bash
# =============================================================================
# Onswitchopensips — fix portal HTTP 500 / login (migrations + admin + PHP/nginx).
#
#   curl -fsSL https://raw.githubusercontent.com/xceedconnections/onswitchopensips/main/deploy/fix-portal-login-now.sh \
#     | sudo ONSWITCHOPENSIPS_ADMIN_PASS='Openaccount@123.' bash
# =============================================================================
set -Eeuo pipefail
[[ "$(id -u)" -eq 0 ]] || { echo "Run as root"; exit 1; }

SRC="${ONSWITCHOPENSIPS_SRC_DIR:-/opt/onswitchopensips-src}"
OWN_OPT="${ONSWITCHOPENSIPS_OPT:-/opt/onswitchopensips}"
OWN_ETC="${ONSWITCHOPENSIPS_ETC:-/etc/onswitchopensips}"
OWN_VAR="${ONSWITCHOPENSIPS_VAR:-/var/lib/onswitchopensips}"
ENV_FILE="${OWN_ETC}/onswitchopensips.env"
DOMAIN="${ONSWITCHOPENSIPS_DOMAIN:-voip.xceedconnections.com}"
EMAIL="${ONSWITCHOPENSIPS_ADMIN_EMAIL:-admin@${DOMAIN}}"
PASS="${ONSWITCHOPENSIPS_ADMIN_PASS:-${ONSWITCHOPENSIPS_ADMIN_PASS:-}}"
REPO="https://github.com/xceedconnections/onswitchopensips.git"

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die() { printf 'FATAL: %s\n' "$*" >&2; exit 1; }

[[ -n "$PASS" ]] || die "Set ONSWITCHOPENSIPS_ADMIN_PASS (e.g. Openaccount@123.)"
(( ${#PASS} >= 12 )) || die "Admin password must be at least 12 characters"

export DEBIAN_FRONTEND=noninteractive
apt-get install -y -qq git curl ca-certificates rsync mysql-client \
  php8.3-cli php8.3-fpm php8.3-mysql php8.3-mbstring php8.3-xml php8.3-curl \
  php8.3-zip php8.3-bcmath php8.3-intl nginx >/dev/null || apt-get install -y \
  git curl ca-certificates rsync mysql-client \
  php8.3-cli php8.3-fpm php8.3-mysql php8.3-mbstring php8.3-xml php8.3-curl \
  php8.3-zip php8.3-bcmath php8.3-intl nginx

# --- source ---
if [[ ! -d "${SRC}/.git" ]]; then
  rm -rf "$SRC"
  git clone --depth 1 "$REPO" "$SRC"
else
  git -C "$SRC" remote set-url origin "$REPO"
  git -C "$SRC" fetch origin main
  git -C "$SRC" reset --hard origin/main
fi
[[ -f "${SRC}/public/index.php" ]] || die "public/index.php missing in ${SRC}"

# Ensure PHP/nginx stages exist if this host never reached stage 80.
if ! systemctl is-active --quiet php8.3-fpm 2>/dev/null || ! systemctl is-active --quiet nginx 2>/dev/null; then
  log "Running deploy stages 80 (PHP/nginx)…"
  bash "${SRC}/deploy/install.sh" --only 80 --yes --non-interactive || true
fi

# Ensure env + release via stage 90 (migrations + deploy). Skip admin here; we reset below.
log "Running deploy stage 90 (app deploy + migrations)…"
export ONSWITCHOPENSIPS_DOMAIN="$DOMAIN"
export ONSWITCHOPENSIPS_ADMIN_EMAIL="$EMAIL"
export ONSWITCHOPENSIPS_ADMIN_PASS="$PASS"
export APP_SRC="$SRC"
export SKIP_ADMIN=1
bash "${SRC}/deploy/install.sh" --only 90 --yes --non-interactive

CUR="$(readlink -f "${OWN_OPT}/current" 2>/dev/null || true)"
[[ -f "${CUR}/public/index.php" ]] || die "portal release missing at ${OWN_OPT}/current"
[[ -f "$ENV_FILE" ]] || die "${ENV_FILE} missing after stage 90"

# Force migrations again (idempotent) in case stage 90 skipped them.
log "Applying migrations…"
if [[ -f "${CUR}/bin/migrate.php" ]]; then
  runuser -u onswitchopensips -- env ONSWITCHOPENSIPS_ENV_FILE="$ENV_FILE" php "${CUR}/bin/migrate.php" \
    || env ONSWITCHOPENSIPS_ENV_FILE="$ENV_FILE" php "${CUR}/bin/migrate.php" \
    || die "migrate.php failed"
fi

TABLES="$(mysql --protocol=socket -uroot -N -B -e \
  "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='onswitchopensips'" 2>/dev/null || echo 0)"
log "onswitchopensips tables: ${TABLES}"
[[ "${TABLES}" -gt 5 ]] || die "onswitchopensips DB still empty (${TABLES} tables) — migrations did not apply"

# Create or reset admin password
log "Setting admin ${EMAIL}…"
set +e
printf '%s' "$PASS" | runuser -u onswitchopensips -- env ONSWITCHOPENSIPS_ENV_FILE="$ENV_FILE" \
  php "${CUR}/bin/create-admin.php" --email="$EMAIL" --password-stdin --reset-password
rc=$?
set -e
[[ $rc -eq 0 ]] || die "create-admin failed rc=${rc}"

install -d -m 0750 -o onswitchopensips -g onswitchopensips "${OWN_VAR}/storage/cache" "${OWN_VAR}/storage/uploads" 2>/dev/null || true
chmod 0755 /opt/onswitchopensips /opt/onswitchopensips/releases 2>/dev/null || true
chmod 0751 "$CUR" 2>/dev/null || true
chmod -R go+rX "${CUR}/public" 2>/dev/null || true
id www-data >/dev/null 2>&1 && usermod -aG onswitchopensips www-data 2>/dev/null || true

systemctl restart php8.3-fpm
nginx -t
systemctl reload nginx || systemctl restart nginx

umask 077
cat > /root/onswitchopensips-credentials.txt <<EOF
Onswitchopensips admin
URL:      https://${DOMAIN}/login
Email:    ${EMAIL}
Password: ${PASS}
Generated: $(date -u -Iseconds)
EOF
chmod 600 /root/onswitchopensips-credentials.txt

CODE="$(curl -ks -o /tmp/ow-login.html -w '%{http_code}' "https://127.0.0.1/login" -H "Host: ${DOMAIN}" || true)"
log "GET /login -> HTTP ${CODE}"
head -c 240 /tmp/ow-login.html 2>/dev/null; echo
[[ "$CODE" == "200" ]] || {
  log "Still not 200 — last PHP errors:"
  tail -n 40 /var/log/onswitchopensips/php-fpm-error.log 2>/dev/null || true
  tail -n 40 /var/log/nginx/onswitchopensips.error.log 2>/dev/null || true
  die "portal login still broken (HTTP ${CODE})"
}

echo
echo "OK — portal login should work:"
echo "  URL:   https://${DOMAIN}/login"
echo "  Email: ${EMAIL}"
echo "  Pass:  (see /root/onswitchopensips-credentials.txt)"
