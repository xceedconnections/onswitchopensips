#!/usr/bin/env bash
# Record every INVITE that fails digest auth. The challenge used to exit before ACC,
# so portal CDRs froze even while calls were still hitting the switch.
#
#   sudo bash /opt/onswitchopensips-src/deploy/fix-invite-unauth-cdr.sh
#
set -euo pipefail
[[ "$(id -u)" -eq 0 ]] || { echo "Run as root"; exit 1; }

CFG="${OPENSIPS_CFG:-/etc/opensips/opensips.cfg}"
[[ -f "$CFG" ]] || { echo "missing $CFG"; exit 1; }
chattr -i "$CFG" 2>/dev/null || true

changed="$(python3 - "$CFG" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8", errors="replace").read()
needle = 'acc_db_request("401 Unauthorized", "acc");'
if needle in text:
    print("already")
    raise SystemExit(0)

old = '''\t\t\txlog("L_WARN", "INVITE unauthorized from=$si\\n");
\t\t\tproxy_challenge("", "auth");
'''
new = '''\t\t\txlog("L_WARN", "INVITE unauthorized from=$si\\n");
\t\t\t$acc_extra(src) = $fU;
\t\t\t$acc_extra(dst) = $rU;
\t\t\t$acc_extra(cli) = $fU;
\t\t\t$acc_extra(ip) = $si;
\t\t\tacc_db_request("401 Unauthorized", "acc");
\t\t\tproxy_challenge("", "auth");
'''
if old not in text:
    marker = 'xlog("L_WARN", "INVITE unauthorized from=$si\\n");'
    idx = text.find(marker)
    if idx < 0:
        print("missing", file=sys.stderr)
        raise SystemExit(0)
    insert = (
        marker + "\n"
        '\t\t\t$acc_extra(src) = $fU;\n'
        '\t\t\t$acc_extra(dst) = $rU;\n'
        '\t\t\t$acc_extra(cli) = $fU;\n'
        '\t\t\t$acc_extra(ip) = $si;\n'
        '\t\t\tacc_db_request("401 Unauthorized", "acc");'
    )
    text = text.replace(marker, insert, 1)
else:
    text = text.replace(old, new, 1)

open(path, "w", encoding="utf-8").write(text)
print("patched")
PY
)"

if [[ "$changed" == "already" ]]; then
  echo "unauthorized INVITE ACC already present"
  exit 0
fi
if [[ "$changed" != "patched" ]]; then
  echo "WARN: INVITE unauthorized block not found; cfg unchanged" >&2
  exit 0
fi

echo "patched unauthorized INVITE accounting"
if command -v opensips >/dev/null 2>&1; then
  opensips -C -f "$CFG"
fi
if systemctl is-active --quiet opensips; then
  systemctl restart opensips
  echo "OpenSIPS restarted with unauthorized INVITE accounting"
fi
