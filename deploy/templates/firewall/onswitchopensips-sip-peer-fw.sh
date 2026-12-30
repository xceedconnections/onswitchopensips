#!/usr/bin/env bash
# Manage SIP:5060 firewall policy for Onswitchopensips.
# Usage:
#   onswitchopensips-sip-peer-fw sync <username> <ip[,ip2,...]> <peer_port>
#   onswitchopensips-sip-peer-fw remove <username>
#   onswitchopensips-sip-peer-fw sync-trunk <trunk_id> <ip[,ip2,...]> <sip_port>
#   onswitchopensips-sip-peer-fw remove-trunk <trunk_id>
#   onswitchopensips-sip-peer-fw ensure-mode <open|locked>
#   onswitchopensips-sip-peer-fw purge-legacy
#   onswitchopensips-sip-peer-fw sync-deny <ip[,ip2,...]|->
#   onswitchopensips-sip-peer-fw list
#
# locked = deny world SIP; only peer/trunk allow rules
# open   = allow world SIP (password/digest softphones from any IP)
set -euo pipefail

STATE_DIR=/var/lib/onswitchopensips/sip-peer-fw
TRUNK_STATE_DIR=/var/lib/onswitchopensips/sip-trunk-fw
MODE_FILE=/var/lib/onswitchopensips/sip-fw-mode
SIP_LISTEN="${SIP_PORT:-5060}"
SIP_TLS="${SIP_TLS_PORT:-5061}"

die() { echo "ERR:$1" >&2; exit 1; }

safe_user() {
  local u="${1:-}"
  [[ "$u" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || die "invalid username"
  echo "$u"
}

safe_trunk() {
  local t="${1:-}"
  [[ "$t" =~ ^[0-9]{1,10}$ ]] || die "invalid trunk id"
  echo "$t"
}

safe_ip() {
  local ip="${1:-}"
  [[ "$ip" =~ ^[0-9a-fA-F:.]+$ ]] || die "invalid ip"
  echo "$ip"
}

safe_ips() {
  local raw="${1:-}" out=() one
  IFS=',' read -r -a parts <<< "$raw"
  for one in "${parts[@]}"; do
    one="$(echo "$one" | tr -d '[:space:]')"
    [[ -n "$one" ]] || continue
    out+=("$(safe_ip "$one")")
  done
  ((${#out[@]} > 0)) || die "invalid ip list"
  echo "${out[*]}"
}

safe_port() {
  local p="${1:-0}"
  [[ "$p" =~ ^[0-9]+$ ]] || die "invalid port"
  (( p >= 0 && p <= 65535 )) || die "invalid port"
  echo "$p"
}

backend() {
  if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
    echo firewalld
  elif command -v ufw >/dev/null 2>&1; then
    echo ufw
  else
    echo none
  fi
}

mkdir -p "$STATE_DIR" "$TRUNK_STATE_DIR"
chmod 0750 "$STATE_DIR" "$TRUNK_STATE_DIR" 2>/dev/null || true

# Serialize UFW numbered deletes so a portal save cannot race the 1-minute cron.
LOCK_FILE=/var/lock/onswitchopensips-sip-peer-fw.lock
mkdir -p /var/lock
exec 9>"$LOCK_FILE"
flock -w 45 9 || die "firewall helper busy"

state_file() { echo "$STATE_DIR/$(safe_user "$1").env"; }
trunk_state_file() { echo "$TRUNK_STATE_DIR/$(safe_trunk "$1").env"; }

read_state() {
  local f
  f="$(state_file "$1")"
  IP=""; IPS=""; PORTS=""
  [[ -f "$f" ]] || return 1
  # shellcheck disable=SC1090
  source "$f"
  return 0
}

read_trunk_state() {
  local f
  f="$(trunk_state_file "$1")"
  IP=""; IPS=""; PORTS=""
  [[ -f "$f" ]] || return 1
  # shellcheck disable=SC1090
  source "$f"
  return 0
}

write_state() {
  local user="$1" ips="$2" ports="$3"
  local f first
  f="$(state_file "$user")"
  first="${ips%%,*}"
  cat >"$f" <<EOF
IP=${first}
IPS=${ips}
PORTS=${ports}
EOF
  chmod 0640 "$f" 2>/dev/null || true
}

write_trunk_state() {
  local tid="$1" ips="$2" ports="$3"
  local f first
  f="$(trunk_state_file "$tid")"
  first="${ips%%,*}"
  cat >"$f" <<EOF
IP=${first}
IPS=${ips}
PORTS=${ports}
EOF
  chmod 0640 "$f" 2>/dev/null || true
}

clear_state() {
  rm -f "$(state_file "$1")" 2>/dev/null || true
}

clear_trunk_state() {
  rm -f "$(trunk_state_file "$1")" 2>/dev/null || true
}

norm_csv() {
  local raw="${1:-}"
  echo "$raw" | tr ', ' '\n' | sed '/^$/d' | sort -u | paste -sd, -
}

desired_ports() {
  local extra="${1:-0}" ports=()
  ports+=("$SIP_LISTEN")
  ports+=("$SIP_TLS")
  if [[ "$extra" != "0" && "$extra" != "$SIP_LISTEN" && "$extra" != "$SIP_TLS" ]]; then
    ports+=("$extra")
  fi
  printf '%s\n' "${ports[@]}" | sort -n | uniq | paste -sd, -
}

user_state_unchanged() {
  local user="$1" ips="$2" ports="$3"
  read_state "$user" || return 1
  [[ "$(norm_csv "${IPS:-${IP:-}}")" == "$(norm_csv "$ips")" ]] || return 1
  [[ "$(norm_csv "${PORTS:-}")" == "$(norm_csv "$ports")" ]] || return 1
  return 0
}

trunk_state_unchanged() {
  local tid="$1" ips="$2" ports="$3"
  read_trunk_state "$tid" || return 1
  [[ "$(norm_csv "${IPS:-${IP:-}}")" == "$(norm_csv "$ips")" ]] || return 1
  [[ "$(norm_csv "${PORTS:-}")" == "$(norm_csv "$ports")" ]] || return 1
  return 0
}

# --- firewalld ---
fw_remove_rule() {
  local ip="$1" port="$2" proto="$3"
  local rule
  rule="rule family=\"ipv4\" source address=\"${ip}\" port port=\"${port}\" protocol=\"${proto}\" accept"
  firewall-cmd --permanent --remove-rich-rule="${rule}" >/dev/null 2>&1 || true
  if [[ "$ip" == *:* ]]; then
    rule="rule family=\"ipv6\" source address=\"${ip}\" port port=\"${port}\" protocol=\"${proto}\" accept"
    firewall-cmd --permanent --remove-rich-rule="${rule}" >/dev/null 2>&1 || true
  fi
}

fw_add_rule() {
  local ip="$1" port="$2" proto="$3"
  local rule fam
  if [[ "$ip" == *:* ]]; then
    fam=ipv6
  else
    fam=ipv4
  fi
  rule="rule family=\"${fam}\" source address=\"${ip}\" port port=\"${port}\" protocol=\"${proto}\" accept"
  firewall-cmd --permanent --add-rich-rule="${rule}" >/dev/null 2>&1 || true
}

fw_remove_user() {
  local user="$1"
  local ip p ips
  read_state "$user" || return 0
  ips="${IPS:-$IP}"
  for ip in ${ips//,/ }; do
    [[ -n "$ip" ]] || continue
    for p in ${PORTS//,/ }; do
      [[ -n "$p" ]] || continue
      fw_remove_rule "$ip" "$p" udp
      fw_remove_rule "$ip" "$p" tcp
    done
  done
  clear_state "$user"
}

fw_remove_trunk() {
  local tid="$1"
  local ip p ips
  read_trunk_state "$tid" || return 0
  ips="${IPS:-$IP}"
  for ip in ${ips//,/ }; do
    [[ -n "$ip" ]] || continue
    for p in ${PORTS//,/ }; do
      [[ -n "$p" ]] || continue
      fw_remove_rule "$ip" "$p" udp
      fw_remove_rule "$ip" "$p" tcp
    done
  done
  clear_trunk_state "$tid"
}

fw_sync_user() {
  local user="$1" ip_list="$2" peer_port="$3"
  local ports=() p ip ips_csv
  fw_remove_user "$user"
  ports+=("$SIP_LISTEN")
  ports+=("$SIP_TLS")
  if [[ "$peer_port" != "0" && "$peer_port" != "$SIP_LISTEN" && "$peer_port" != "$SIP_TLS" ]]; then
    ports+=("$peer_port")
  fi
  for ip in $ip_list; do
    for p in "${ports[@]}"; do
      fw_add_rule "$ip" "$p" udp
      fw_add_rule "$ip" "$p" tcp
    done
  done
  firewall-cmd --reload >/dev/null 2>&1 || true
  local joined
  joined=$(IFS=,; echo "${ports[*]}")
  ips_csv=$(echo "$ip_list" | tr ' ' ',')
  write_state "$user" "$ips_csv" "$joined"
  echo "OK firewalld sync user=${user} ips=${ips_csv} ports=${joined}"
}

fw_sync_trunk() {
  local tid="$1" ip_list="$2" sip_port="$3"
  local ports=() p ip ips_csv
  fw_remove_trunk "$tid"
  ports+=("$SIP_LISTEN")
  ports+=("$SIP_TLS")
  if [[ "$sip_port" != "0" && "$sip_port" != "$SIP_LISTEN" && "$sip_port" != "$SIP_TLS" ]]; then
    ports+=("$sip_port")
  fi
  for ip in $ip_list; do
    for p in "${ports[@]}"; do
      fw_add_rule "$ip" "$p" udp
      fw_add_rule "$ip" "$p" tcp
    done
  done
  firewall-cmd --reload >/dev/null 2>&1 || true
  local joined
  joined=$(IFS=,; echo "${ports[*]}")
  ips_csv=$(echo "$ip_list" | tr ' ' ',')
  write_trunk_state "$tid" "$ips_csv" "$joined"
  echo "OK firewalld sync trunk=${tid} ips=${ips_csv} ports=${joined}"
}

fw_ensure_mode() {
  local mode="$1"
  if [[ "$(cat "$MODE_FILE" 2>/dev/null || true)" == "$mode" ]]; then
    echo "OK firewalld mode=${mode} unchanged"
    return
  fi
  if [[ "$mode" == "open" ]]; then
    firewall-cmd --permanent --add-port="${SIP_LISTEN}/udp" >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="${SIP_LISTEN}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="${SIP_TLS}/tcp" >/dev/null 2>&1 || true
  else
    firewall-cmd --permanent --remove-port="${SIP_LISTEN}/udp" >/dev/null 2>&1 || true
    firewall-cmd --permanent --remove-port="${SIP_LISTEN}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --permanent --remove-port="${SIP_TLS}/tcp" >/dev/null 2>&1 || true
  fi
  firewall-cmd --reload >/dev/null 2>&1 || true
  echo "$mode" >"$MODE_FILE"
  echo "OK firewalld mode=${mode} sip=${SIP_LISTEN}"
}

# --- ufw ---
ufw_delete_comment() {
  local comment="$1"
  local nums line n
  mapfile -t nums < <(ufw status numbered 2>/dev/null | grep -F "$comment" | sed -n 's/^\[\s*\([0-9]\+\)\].*/\1/p' | sort -rn || true)
  for n in "${nums[@]:-}"; do
    [[ -n "$n" ]] || continue
    yes | ufw delete "$n" >/dev/null 2>&1 || true
  done
}

ufw_remove_user() {
  local user="$1"
  local comment="onswitchopensips-peer:${user}"
  ufw_delete_comment "$comment"
  clear_state "$user"
}

ufw_remove_trunk() {
  local tid="$1"
  local comment="onswitchopensips-trunk:${tid}"
  ufw_delete_comment "$comment"
  clear_trunk_state "$tid"
}

ufw_sync_user() {
  local user="$1" ip_list="$2" peer_port="$3"
  local comment="onswitchopensips-peer:${user}"
  local ports=() p ip ips_csv
  ufw_remove_user "$user"
  ports+=("$SIP_LISTEN")
  ports+=("$SIP_TLS")
  if [[ "$peer_port" != "0" && "$peer_port" != "$SIP_LISTEN" && "$peer_port" != "$SIP_TLS" ]]; then
    ports+=("$peer_port")
  fi
  for ip in $ip_list; do
    for p in "${ports[@]}"; do
      ufw allow from "$ip" to any port "$p" proto udp comment "$comment" >/dev/null 2>&1 || true
      ufw allow from "$ip" to any port "$p" proto tcp comment "$comment" >/dev/null 2>&1 || true
    done
  done
  local joined
  joined=$(IFS=,; echo "${ports[*]}")
  ips_csv=$(echo "$ip_list" | tr ' ' ',')
  write_state "$user" "$ips_csv" "$joined"
  echo "OK ufw sync user=${user} ips=${ips_csv} ports=${joined}"
}

ufw_sync_trunk() {
  local tid="$1" ip_list="$2" sip_port="$3"
  local comment="onswitchopensips-trunk:${tid}"
  local ports=() p ip ips_csv
  ufw_remove_trunk "$tid"
  ports+=("$SIP_LISTEN")
  ports+=("$SIP_TLS")
  if [[ "$sip_port" != "0" && "$sip_port" != "$SIP_LISTEN" && "$sip_port" != "$SIP_TLS" ]]; then
    ports+=("$sip_port")
  fi
  for ip in $ip_list; do
    for p in "${ports[@]}"; do
      ufw allow from "$ip" to any port "$p" proto udp comment "$comment" >/dev/null 2>&1 || true
      ufw allow from "$ip" to any port "$p" proto tcp comment "$comment" >/dev/null 2>&1 || true
    done
  done
  local joined
  joined=$(IFS=,; echo "${ports[*]}")
  ips_csv=$(echo "$ip_list" | tr ' ' ',')
  write_trunk_state "$tid" "$ips_csv" "$joined"
  echo "OK ufw sync trunk=${tid} ips=${ips_csv} ports=${joined}"
}

ufw_ensure_mode() {
  local mode="$1"
  if [[ "$(cat "$MODE_FILE" 2>/dev/null || true)" == "$mode" ]]; then
    echo "OK ufw mode=${mode} unchanged"
    return
  fi
  # Remove installer world-open comments and our managed world rules
  ufw_delete_comment "sip udp"
  ufw_delete_comment "sip tcp"
  ufw_delete_comment "onswitchopensips-sip-world"
  if [[ "$mode" == "open" ]]; then
    ufw allow "${SIP_LISTEN}/udp" comment 'onswitchopensips-sip-world' >/dev/null 2>&1 || true
    ufw allow "${SIP_LISTEN}/tcp" comment 'onswitchopensips-sip-world' >/dev/null 2>&1 || true
    ufw allow "${SIP_TLS}/tcp" comment 'onswitchopensips-sip-world' >/dev/null 2>&1 || true
  fi
  echo "$mode" >"$MODE_FILE"
  echo "OK ufw mode=${mode} sip=${SIP_LISTEN}"
}

cmd_sync() {
  local user ip_list peer_port be ports ips_csv
  user="$(safe_user "${1:-}")"
  ip_list="$(safe_ips "${2:-}")"
  peer_port="$(safe_port "${3:-0}")"
  ports="$(desired_ports "$peer_port")"
  ips_csv="$(echo "$ip_list" | tr ' ' ',')"
  if user_state_unchanged "$user" "$ips_csv" "$ports"; then
    echo "OK sync user=${user} unchanged"
    return
  fi
  be="$(backend)"
  case "$be" in
    firewalld) fw_sync_user "$user" "$ip_list" "$peer_port" ;;
    ufw)       ufw_sync_user "$user" "$ip_list" "$peer_port" ;;
    *) die "no firewalld/ufw backend" ;;
  esac
}

cmd_remove() {
  local user be
  user="$(safe_user "${1:-}")"
  if [[ ! -f "$(state_file "$user")" ]]; then
    echo "OK remove ${user} unchanged"
    return
  fi
  be="$(backend)"
  case "$be" in
    firewalld) fw_remove_user "$user"; firewall-cmd --reload >/dev/null 2>&1 || true; echo "OK firewalld removed ${user}" ;;
    ufw)       ufw_remove_user "$user"; echo "OK ufw removed ${user}" ;;
    *) clear_state "$user"; echo "OK state cleared ${user} (no firewall backend)" ;;
  esac
}

cmd_sync_trunk() {
  local tid ip_list sip_port be ports ips_csv
  tid="$(safe_trunk "${1:-}")"
  ip_list="$(safe_ips "${2:-}")"
  sip_port="$(safe_port "${3:-5060}")"
  ports="$(desired_ports "$sip_port")"
  ips_csv="$(echo "$ip_list" | tr ' ' ',')"
  if trunk_state_unchanged "$tid" "$ips_csv" "$ports"; then
    echo "OK sync trunk=${tid} unchanged"
    return
  fi
  be="$(backend)"
  case "$be" in
    firewalld) fw_sync_trunk "$tid" "$ip_list" "$sip_port" ;;
    ufw)       ufw_sync_trunk "$tid" "$ip_list" "$sip_port" ;;
    *) die "no firewalld/ufw backend" ;;
  esac
}

cmd_remove_trunk() {
  local tid be
  tid="$(safe_trunk "${1:-}")"
  if [[ ! -f "$(trunk_state_file "$tid")" ]]; then
    echo "OK remove trunk ${tid} unchanged"
    return
  fi
  be="$(backend)"
  case "$be" in
    firewalld) fw_remove_trunk "$tid"; firewall-cmd --reload >/dev/null 2>&1 || true; echo "OK firewalld removed trunk ${tid}" ;;
    ufw)       ufw_remove_trunk "$tid"; echo "OK ufw removed trunk ${tid}" ;;
    *) clear_trunk_state "$tid"; echo "OK trunk state cleared ${tid}" ;;
  esac
}

cmd_ensure_mode() {
  local mode="${1:-}" be
  [[ "$mode" == "open" || "$mode" == "locked" ]] || die "mode must be open|locked"
  be="$(backend)"
  case "$be" in
    firewalld) fw_ensure_mode "$mode" ;;
    ufw)       ufw_ensure_mode "$mode" ;;
    *) die "no firewalld/ufw backend" ;;
  esac
}

# UFW ESTABLISHED accepts SIP before user DENY rules, so drop at INPUT top (same as ASR).
ipt_deny_bin() {
  if [[ "${1:-}" == *:* ]]; then echo ip6tables; else echo iptables; fi
}

ipt_clear_deny_disabled() {
  local bin spec
  for bin in iptables ip6tables; do
    command -v "$bin" >/dev/null 2>&1 || continue
    while true; do
      spec="$("$bin" -S INPUT 2>/dev/null | grep -F 'onswitchopensips-deny-disabled' | head -1 || true)"
      [[ -n "$spec" ]] || break
      # shellcheck disable=SC2086
      eval "$bin -D ${spec#-A }" >/dev/null 2>&1 || break
    done
  done
}

ipt_flush_conntrack() {
  local ip="$1"
  if command -v conntrack >/dev/null 2>&1; then
    conntrack -D -s "$ip" >/dev/null 2>&1 || true
  fi
}

DENY_FILE=/var/lib/onswitchopensips/sip-deny-disabled.ips

cmd_sync_deny() {
  local raw="${1:-}" be ip bin proto want
  if [[ -z "$raw" || "$raw" == "-" ]]; then
    want=""
  else
    want="$(norm_csv "$(safe_ips "$raw" | tr ' ' ',')")"
  fi
  if [[ -f "$DENY_FILE" && "$(cat "$DENY_FILE" 2>/dev/null || true)" == "$want" ]]; then
    echo "OK deny-disabled unchanged"
    return
  fi
  be="$(backend)"
  ipt_clear_deny_disabled
  case "$be" in
    ufw)
      ufw_delete_comment "onswitchopensips-deny-disabled"
      ;;
  esac
  if [[ -n "$raw" && "$raw" != "-" ]]; then
    for ip in $(safe_ips "$raw"); do
      bin="$(ipt_deny_bin "$ip")"
      if command -v "$bin" >/dev/null 2>&1; then
        for proto in udp tcp; do
          "$bin" -I INPUT 1 -s "$ip" -p "$proto" --dport "$SIP_LISTEN" \
            -m comment --comment "onswitchopensips-deny-disabled" -j DROP >/dev/null 2>&1 || true
        done
      fi
      if [[ "$be" == "ufw" ]]; then
        ufw insert 1 deny from "$ip" to any port "$SIP_LISTEN" proto udp comment 'onswitchopensips-deny-disabled' >/dev/null 2>&1 \
          || ufw deny from "$ip" to any port "$SIP_LISTEN" proto udp comment 'onswitchopensips-deny-disabled' >/dev/null 2>&1 || true
        ufw insert 1 deny from "$ip" to any port "$SIP_LISTEN" proto tcp comment 'onswitchopensips-deny-disabled' >/dev/null 2>&1 \
          || ufw deny from "$ip" to any port "$SIP_LISTEN" proto tcp comment 'onswitchopensips-deny-disabled' >/dev/null 2>&1 || true
      fi
      ipt_flush_conntrack "$ip"
    done
  fi
  printf '%s' "$want" >"$DENY_FILE"
  chmod 0640 "$DENY_FILE" 2>/dev/null || true
  echo "OK deny-disabled sip=${SIP_LISTEN} backend=${be}"
}

cmd_purge_legacy() {
  local be stamp=/var/lib/onswitchopensips/sip-legacy-purged
  if [[ -f "$stamp" ]]; then
    echo "OK legacy purge unchanged"
    return
  fi
  be="$(backend)"
  case "$be" in
    ufw)
      ufw_delete_comment "ownswitch-peer:"
      ufw_delete_comment "ownswitch-trunk:"
      echo "OK ufw purged legacy ownswitch peer/trunk comments"
      ;;
    firewalld)
      echo "OK firewalld legacy purge skipped"
      ;;
    *)
      echo "OK no firewall backend"
      ;;
  esac
  touch "$stamp" 2>/dev/null || true
}

cmd_list() {
  local f base
  echo "backend=$(backend)"
  echo "sip_listen=${SIP_LISTEN}"
  echo "mode=$(cat "$MODE_FILE" 2>/dev/null || echo unknown)"
  for f in "$STATE_DIR"/*.env; do
    [[ -f "$f" ]] || continue
    base="$(basename "$f" .env)"
    # shellcheck disable=SC1090
    source "$f"
    echo "user=${base} ips=${IPS:-${IP:-}} ports=${PORTS:-}"
  done
  for f in "$TRUNK_STATE_DIR"/*.env; do
    [[ -f "$f" ]] || continue
    base="$(basename "$f" .env)"
    # shellcheck disable=SC1090
    source "$f"
    echo "trunk=${base} ips=${IPS:-${IP:-}} ports=${PORTS:-}"
  done
}

case "${1:-}" in
  sync)         shift; cmd_sync "$@" ;;
  remove)       shift; cmd_remove "$@" ;;
  sync-trunk)   shift; cmd_sync_trunk "$@" ;;
  remove-trunk) shift; cmd_remove_trunk "$@" ;;
  ensure-mode)  shift; cmd_ensure_mode "$@" ;;
  purge-legacy) shift; cmd_purge_legacy "$@" ;;
  sync-deny)    shift; cmd_sync_deny "$@" ;;
  list)         shift; cmd_list "$@" ;;
  *)
    echo "usage: $0 {sync|remove|sync-trunk|remove-trunk|ensure-mode|purge-legacy|sync-deny|list}" >&2
    exit 2
    ;;
esac
