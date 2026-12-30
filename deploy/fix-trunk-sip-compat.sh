#!/usr/bin/env bash
# Make outbound trunks speak a wholesale SIP identity that Asterisk, VOS3000,
# OpenSIPS, FreeSWITCH, Kamailio, Sippy, 46Lab, SIPNav and other SIP switches accept:
# numeric From, PAI/RPID, Contact = this switch, hostname/SRV ACL, optional TLS 5061.
#
#   sudo bash /opt/onswitchopensips-src/deploy/fix-trunk-sip-compat.sh
#
set -euo pipefail
[[ "$(id -u)" -eq 0 ]] || { echo "Run as root"; exit 1; }

SRC="${ONSWITCHOPENSIPS_SRC_DIR:-/opt/onswitchopensips-src}"
CFG="${OPENSIPS_CFG:-/etc/opensips/opensips.cfg}"
TPL="$SRC/deploy/templates/opensips.cfg.tpl"
ENV_FILE=/etc/onswitchopensips/onswitchopensips.env
INSTALL_CONF=/etc/onswitchopensips/install.conf

[[ -f "$CFG" ]] || { echo "missing $CFG"; exit 1; }
[[ -f "$TPL" ]] || { echo "missing $TPL"; exit 1; }

PUBLIC_IP=""
if [[ -f "$INSTALL_CONF" ]]; then
  PUBLIC_IP="$(grep -E '^PUBLIC_IP=' "$INSTALL_CONF" | tail -n1 | cut -d= -f2- | tr -d '[:space:]' || true)"
fi
if [[ -z "$PUBLIC_IP" ]]; then
  PUBLIC_IP="$(grep -oE 'as [0-9.]+:5060' "$CFG" | head -n1 | awk '{print $2}' | cut -d: -f1 || true)"
fi
if [[ -z "$PUBLIC_IP" ]]; then
  PUBLIC_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
fi
echo "Public SIP host: ${PUBLIC_IP:-unknown}"

chattr -i "$CFG" 2>/dev/null || true
BAK="/var/backups/onswitchopensips-config/opensips.cfg.trunk-compat.$(date -u +%Y%m%d%H%M%S)"
mkdir -p "$(dirname "$BAK")"
cp -a "$CFG" "$BAK"

python3 - "$CFG" "$TPL" "$PUBLIC_IP" <<'PY'
import re, sys
cfg_path, tpl_path, public_ip = sys.argv[1], sys.argv[2], sys.argv[3]
cfg = open(cfg_path, encoding="utf-8", errors="replace").read()
tpl = open(tpl_path, encoding="utf-8", errors="replace").read().replace("@@PUBLIC_IP@@", public_ip)

def extract_route(text, name):
    start = text.find("route[%s]" % name)
    if start < 0:
        return None
    i = text.find("{", start)
    if i < 0:
        return None
    depth = 0
    for j in range(i, len(text)):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return text[start:j+1]
    return None

def replace_route(text, name, new_route):
    old = extract_route(text, name)
    if old is None:
        return text + "\n\n" + new_route + "\n", "appended"
    if old.strip() == new_route.strip():
        return text, "already"
    return text.replace(old, new_route, 1), "replaced"

changed = False
for name in ("apply_media", "apply_trunk_attrs"):
    route = extract_route(tpl, name)
    if not route:
        print("WARN: template missing route[%s]" % name)
        continue
    cfg, how = replace_route(cfg, name, route)
    print("route[%s]: %s" % (name, how))
    if how != "already":
        changed = True

open(cfg_path, "w", encoding="utf-8").write(cfg)
print("cfg_changed=%s" % ("1" if changed else "0"))
PY

if ! opensips -c -f "$CFG"; then
  echo "ERROR: opensips -c failed after trunk route patch — restoring $BAK" >&2
  cp -a "$BAK" "$CFG"
  opensips -c -f "$CFG" || true
  exit 1
fi

# TLS 5061 so trunks set to TLS can connect (UDP/TCP 5060 stay the default).
# OpenSIPS 3.6 tls_mgm requires a [domain] prefix on certificate parameters.
ROUTE_OK="/tmp/opensips.cfg.trunk-routes.$$"
cp -a "$CFG" "$ROUTE_OK"
tls_changed=0
MODDIR=""
for d in /usr/lib/x86_64-linux-gnu/opensips/modules /usr/lib64/opensips/modules /usr/lib/opensips/modules; do
  if [[ -f "$d/proto_tls.so" ]]; then
    MODDIR="$d"
    break
  fi
done
if [[ -n "$MODDIR" ]]; then
  DOMAIN=""
  if [[ -f "$INSTALL_CONF" ]]; then
    DOMAIN="$(grep -E '^ONSWITCHOPENSIPS_DOMAIN=' "$INSTALL_CONF" | tail -n1 | cut -d= -f2- | tr -d '[:space:]' || true)"
  fi
  CERT=""
  KEY=""
  for d in "/etc/letsencrypt/live/${DOMAIN}" /etc/letsencrypt/live/opensips.vcdialler.com /etc/letsencrypt/live/voip.xceedconnections.com; do
    if [[ -f "$d/fullchain.pem" && -f "$d/privkey.pem" ]]; then
      CERT="$d/fullchain.pem"
      KEY="$d/privkey.pem"
      break
    fi
  done
  if [[ -n "$CERT" && -n "$KEY" ]]; then
    install -d -m 0750 -o root -g opensips /etc/opensips/tls-live 2>/dev/null || install -d -m 0750 /etc/opensips/tls-live
    cp -L "$CERT" /etc/opensips/tls-live/cert.pem
    cp -L "$KEY" /etc/opensips/tls-live/key.pem
    chown root:opensips /etc/opensips/tls-live/cert.pem /etc/opensips/tls-live/key.pem 2>/dev/null || true
    chmod 0640 /etc/opensips/tls-live/cert.pem /etc/opensips/tls-live/key.pem
    TLS_LIB=""
    if [[ -f "$MODDIR/tls_openssl.so" ]]; then
      TLS_LIB="tls_openssl.so"
    elif [[ -f "$MODDIR/tls_wolfssl.so" ]]; then
      TLS_LIB="tls_wolfssl.so"
    fi
    python3 - "$CFG" "$PUBLIC_IP" "$TLS_LIB" <<'PY'
import sys
path, public_ip, tls_lib = sys.argv[1], sys.argv[2], sys.argv[3]
text = open(path, encoding="utf-8", errors="replace").read()
orig = text
mods = []
if tls_lib and ('loadmodule "%s"' % tls_lib) not in text:
    mods.append('loadmodule "%s"' % tls_lib)
if 'loadmodule "tls_mgm.so"' not in text:
    mods.append('loadmodule "tls_mgm.so"')
if 'loadmodule "proto_tls.so"' not in text:
    mods.append('loadmodule "proto_tls.so"')
if mods and 'loadmodule "proto_tcp.so"\n' in text:
    text = text.replace('loadmodule "proto_tcp.so"\n',
                        'loadmodule "proto_tcp.so"\n' + "\n".join(mods) + "\n", 1)
if 'modparam("tls_mgm", "server_domain"' not in text:
    block = (
        'modparam("tls_mgm", "server_domain", "default")\n'
        'modparam("tls_mgm", "certificate", "[default]/etc/opensips/tls-live/cert.pem")\n'
        'modparam("tls_mgm", "private_key", "[default]/etc/opensips/tls-live/key.pem")\n'
        'modparam("tls_mgm", "tls_method", "[default]TLSv1_2")\n'
        'modparam("tls_mgm", "verify_cert", "[default]0")\n'
        'modparam("tls_mgm", "require_cert", "[default]0")\n'
    )
    anchor = 'loadmodule "proto_tls.so"\n'
    if anchor in text:
        text = text.replace(anchor, anchor + block, 1)
    else:
        text = block + text
sock = "socket=tls:0.0.0.0:5061 as %s:5061\n" % (public_ip or "0.0.0.0")
if "socket=tls:" not in text:
    if "socket=tcp:" in text:
        lines = text.splitlines(True)
        out = []
        inserted = False
        for line in lines:
            out.append(line)
            if not inserted and line.startswith("socket=tcp:"):
                out.append(sock)
                inserted = True
        text = "".join(out)
    else:
        text = sock + text
if text != orig:
    open(path, "w", encoding="utf-8").write(text)
    print("tls: patched")
else:
    print("tls: already")
PY
    if opensips -c -f "$CFG"; then
      tls_changed=1
    else
      echo "WARN: TLS 5061 patch failed opensips -c — keeping UDP/TCP trunk routes" >&2
      cp -a "$ROUTE_OK" "$CFG"
    fi
  else
    echo "WARN: TLS certs not found — UDP/TCP trunks still work"
  fi
else
  echo "WARN: proto_tls.so missing — UDP/TCP trunks still work"
fi
rm -f "$ROUTE_OK"

if ! opensips -c -f "$CFG"; then
  echo "ERROR: opensips -c failed — restoring $BAK" >&2
  cp -a "$BAK" "$CFG"
  opensips -c -f "$CFG" || true
  exit 1
fi

if ! cmp -s "$BAK" "$CFG"; then
  systemctl restart opensips
  echo "OpenSIPS restarted with trunk SIP compatibility"
else
  echo "OpenSIPS cfg unchanged"
fi

# Re-resolve hostname/SRV trunks into drouting + carrier ACL, then firewall allows.
SYNC=""
if [[ -f /opt/onswitchopensips/current/bin/sync-opensips-trunks.php ]]; then
  SYNC=/opt/onswitchopensips/current/bin/sync-opensips-trunks.php
elif [[ -f "$SRC/bin/sync-opensips-trunks.php" ]]; then
  SYNC="$SRC/bin/sync-opensips-trunks.php"
fi
if [[ -n "$SYNC" && -f "$ENV_FILE" ]]; then
  sudo -u onswitchopensips env ONSWITCHOPENSIPS_ENV_FILE="$ENV_FILE" /usr/bin/php "$SYNC" || \
    env ONSWITCHOPENSIPS_ENV_FILE="$ENV_FILE" /usr/bin/php "$SYNC" || \
    echo "WARN: trunk sync failed" >&2
fi
if [[ -x /usr/local/sbin/onswitchopensips-sip-peer-fw ]]; then
  ENSURE=""
  if [[ -f /opt/onswitchopensips/current/bin/ensure-sip-firewall-mode.php ]]; then
    ENSURE=/opt/onswitchopensips/current/bin/ensure-sip-firewall-mode.php
  elif [[ -f "$SRC/bin/ensure-sip-firewall-mode.php" ]]; then
    ENSURE="$SRC/bin/ensure-sip-firewall-mode.php"
  fi
  if [[ -n "$ENSURE" ]]; then
    /usr/bin/php "$ENSURE" || echo "WARN: sip firewall ensure failed" >&2
  fi
fi

echo "Trunk SIP compatibility applied (backup $BAK)"
