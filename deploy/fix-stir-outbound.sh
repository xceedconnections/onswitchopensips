#!/usr/bin/env bash
# Add per-trunk STIR/SHAKEN Identity handling to the live OpenSIPS config.
# send_stir=0 removes Identity and still relays. Missing PASSporT never rejects locally.
set -euo pipefail
[[ "$(id -u)" -eq 0 ]] || { echo "Run as root"; exit 1; }

CFG="${OPENSIPS_CFG:-/etc/opensips/opensips.cfg}"
[[ -f "$CFG" ]] || { echo "missing $CFG"; exit 1; }

chattr -i "$CFG" 2>/dev/null || true
BAK="/var/backups/onswitchopensips-config/opensips.cfg.stir.$(date -u +%Y%m%d%H%M%S)"
mkdir -p "$(dirname "$BAK")"
cp -a "$CFG" "$BAK"
if grep -q 'route\[apply_stir_identity\]' "$CFG" && grep -q 'route(apply_stir_identity)' "$CFG"; then
  echo "stir route already present"
else
  python3 - "$CFG" <<'PY'
import sys
path = sys.argv[1]
cfg = open(path, encoding="utf-8", errors="replace").read()
route = r'''
# STIR/SHAKEN is per trunk. send_stir=0 strips Identity and still relays.
# A missing passport never rejects the call on this switch.
route[apply_stir_identity] {
	remove_hf("Identity");
	$var(stir_user) = $dlg_val(os_src);
	if ($var(stir_user) == NULL || $(var(stir_user){s.len}) == 0) {
		$var(stir_user) = $au;
	}
	$var(stir_dst) = $dlg_val(os_dst);
	if ($var(stir_dst) == NULL || $(var(stir_dst){s.len}) < 3) {
		$var(stir_dst) = $rU;
	}
	$var(stir_tid) = $dlg_val(tid);
	if ($var(stir_tid) == NULL || $(var(stir_tid){s.len}) == 0) {
		$var(stir_tid) = "0";
	}
	$var(stir_cli) = $dlg_val(os_cli);
	if ($var(stir_cli) == NULL || $(var(stir_cli){s.len}) == 0) {
		$var(stir_cli) = $fU;
	}
	$var(stir_out) = NULL;
	if (!exec("/usr/local/sbin/os-dial-ask STIR $var(stir_user) $var(stir_dst) $var(stir_tid) $var(stir_cli)", , $var(stir_out))) {
		return;
	}
	if ($var(stir_out) == NULL || $(var(stir_out){s.len}) < 8) {
		return;
	}
	if (!($var(stir_out) =~ "^ON ")) {
		return;
	}
	$var(stir_id) = $(var(stir_out){s.substr,3,8000});
	if ($var(stir_id) != NULL && $(var(stir_id){s.len}) > 20) {
		append_hf("Identity: $var(stir_id)\r\n");
	}
}

'''
needle = "# Persist Delayed Bye / MCD from trunk attrs onto the dialog"
if "route[apply_stir_identity]" not in cfg:
    if needle not in cfg:
        raise SystemExit("delayed-bye marker missing; stir route not inserted")
    cfg = cfg.replace(needle, route + needle, 1)
# Every outbound trunk attempt already logs CLI then relays. Apply STIR there.
import re
pattern = re.compile(r"^([ \t]*)route\(acc_cli_gw\);\n(?![ \t]*route\(apply_stir_identity\);)", re.M)
cfg, count = pattern.subn(r"\1route(acc_cli_gw);\n\1route(apply_stir_identity);\n", cfg)
if "route(apply_stir_identity)" not in cfg:
    raise SystemExit("acc_cli_gw marker missing; stir apply sites not updated")
open(path, "w", encoding="utf-8").write(cfg)
print(f"stir route ready; apply sites updated={count}")
PY
fi

if ! opensips -C -f "$CFG" >/tmp/opensips-stir-check.log 2>&1; then
  echo "OpenSIPS config check failed" >&2
  tail -n 30 /tmp/opensips-stir-check.log >&2
  cp -a "$BAK" "$CFG"
  exit 1
fi
echo "opensips cfg ok"
