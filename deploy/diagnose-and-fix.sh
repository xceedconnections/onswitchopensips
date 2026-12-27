#!/usr/bin/env bash
# Show which Onswitchopensips health checks failed and attempt automatic fixes.
#   curl -fsSL https://raw.githubusercontent.com/xceedconnections/onswitchopensips/main/deploy/diagnose-and-fix.sh | sudo bash
set -Eeuo pipefail
[[ "$(id -u)" -eq 0 ]] || { echo "Run as root"; exit 1; }

SRC="${ONSWITCHOPENSIPS_SRC_DIR:-/opt/onswitchopensips-src}"
REPORT="$(readlink -f /var/lib/onswitchopensips-install/reports/latest.txt 2>/dev/null || true)"
[[ -f "$REPORT" ]] || REPORT="$(ls -1t /var/lib/onswitchopensips-install/reports/deploy-report-*.txt 2>/dev/null | head -n1 || true)"

echo "========== FAIL / WARN from latest report =========="
if [[ -n "${REPORT:-}" && -f "$REPORT" ]]; then
  echo "Report: $REPORT"
  grep -E '\[(FAIL|WARN)\]' "$REPORT" || true
  echo
  grep -A2 'STAGE RESULTS' "$REPORT" | head -n 40 || true
else
  echo "(no report found)"
fi
echo

echo "========== Live service status =========="
for u in mysql redis-server opensips cgrates php8.3-fpm nginx rtpengine rtpengine-daemon \
         onswitchopensips-scheduler.timer onswitchopensips-backup.timer onswitchopensips-worker; do
  st="$(systemctl is-active "$u" 2>/dev/null || echo missing)"
  printf '  %-32s %s\n' "$u" "$st"
done
echo

echo "========== Key paths =========="
echo "  APP_SRC tree     : $SRC (index.php=$( [[ -f $SRC/public/index.php ]] && echo yes || echo NO ))"
echo "  current release  : $(readlink -f /opt/onswitchopensips/current 2>/dev/null || echo missing)"
echo "  placeholder?     : $( [[ -f /opt/onswitchopensips/current/.onswitchopensips-placeholder ]] && echo YES || echo no )"
echo "  onswitchopensips.env    : $( [[ -f /etc/onswitchopensips/onswitchopensips.env ]] && echo present || echo MISSING )"
echo "  Domain           : $(grep -E '^ONSWITCHOPENSIPS_DOMAIN=' /etc/onswitchopensips/install.conf 2>/dev/null || echo unknown)"
echo

# Pull latest installer bits
if [[ -d "$SRC/.git" ]]; then
  git -C "$SRC" fetch --depth 1 origin main >/dev/null 2>&1 || true
  git -C "$SRC" reset --hard origin/main >/dev/null 2>&1 || true
fi
export APP_SRC="$SRC"
export MYSQL_INSTALL_METHOD=direct
export NON_INTERACTIVE=1
export OPENSIPS_ENABLED=1

echo "Handing off to force-finish.sh (runs stages individually with full logs)…"
bash "$SRC/deploy/force-finish.sh"
