#!/usr/bin/env bash
# Privileged fail2ban helper for Onswitchopensips portal (run via sudo as onswitchopensips).
# Usage:
#   onswitchopensips-fail2ban status-all
#   onswitchopensips-fail2ban status [jail]
#   onswitchopensips-fail2ban banned [jail]
#   onswitchopensips-fail2ban unban <ip> [jail]
#   onswitchopensips-fail2ban ban <ip> [jail]
#   onswitchopensips-fail2ban ban-many <jail> <ip> [ip...]
#   onswitchopensips-fail2ban unban-many [jail] <ip> [ip...]
#   onswitchopensips-fail2ban config [jail]
#   onswitchopensips-fail2ban set-config [jail=NAME] maxretry=5 findtime=10m bantime=1h
#   onswitchopensips-fail2ban reload
#   onswitchopensips-fail2ban ip-log <ip>
#   onswitchopensips-fail2ban geo <ip>
#   onswitchopensips-fail2ban allow-list
#   onswitchopensips-fail2ban allow-add <ip>
#   onswitchopensips-fail2ban allow-remove <ip>
#   onswitchopensips-fail2ban inventory
set -euo pipefail

SIP_JAIL=opensips-auth
PORTAL_JAIL=onswitchopensips-portal
DEFAULT_JAIL="${ONSWITCHOPENSIPS_F2B_JAIL:-$SIP_JAIL}"
SIP_JAIL_FILE=/etc/fail2ban/jail.d/onswitchopensips-sip.local
PORTAL_JAIL_FILE=/etc/fail2ban/jail.d/onswitchopensips-portal.local
SIP_FILTER=/etc/fail2ban/filter.d/opensips-auth.conf
PORTAL_FILTER=/etc/fail2ban/filter.d/onswitchopensips-portal.conf
SIP_PORT="${SIP_PORT:-5060}"
SIP_AUTH_LOG=/var/log/opensips/auth.log
ALLOW_FILE=/etc/onswitchopensips/firewall-allowlist.txt

die() { echo "ERR:$1" >&2; exit 1; }

need_f2b() {
  command -v fail2ban-client >/dev/null 2>&1 || die "fail2ban-client missing"
  systemctl is-active --quiet fail2ban 2>/dev/null || die "fail2ban service not active"
}

jail_file() {
  case "$1" in
    opensips-auth) echo "$SIP_JAIL_FILE" ;;
    onswitchopensips-portal) echo "$PORTAL_JAIL_FILE" ;;
    *) echo "" ;;
  esac
}

jail_label() {
  case "$1" in
    opensips-auth) echo "SIP auth" ;;
    onswitchopensips-portal) echo "Portal login" ;;
    *) echo "$1" ;;
  esac
}

known_jails() {
  echo "$SIP_JAIL"
  echo "$PORTAL_JAIL"
}

read_kv() {
  local key="$1" file="$2" def="$3"
  if [[ -f "$file" ]]; then
    local v
    v="$(sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" "$file" | head -1 | tr -d '[:space:]')"
    [[ -n "$v" ]] && { echo "$v"; return; }
  fi
  echo "$def"
}

to_seconds() {
  local v="$1" n u
  if [[ "$v" =~ ^([0-9]+)([smhd])?$ ]]; then
    n="${BASH_REMATCH[1]}"
    u="${BASH_REMATCH[2]:-s}"
    case "$u" in
      s) echo "$n" ;;
      m) echo $((n * 60)) ;;
      h) echo $((n * 3600)) ;;
      d) echo $((n * 86400)) ;;
    esac
    return 0
  fi
  return 1
}

# Full ban list (status output truncates long lists).
jail_banned_ips() {
  local jail="$1" raw
  raw="$(fail2ban-client get "$jail" banip 2>/dev/null || true)"
  if [[ -z "${raw//[[:space:]]/}" ]]; then
    raw="$(fail2ban-client status "$jail" 2>/dev/null | sed -n 's/.*Banned IP list:\s*//p' | head -1 || true)"
  fi
  echo "$raw" | tr ',	' '  ' | xargs || true
}

emit_jail_status() {
  local jail="$1"
  local raw currently currently_list total
  echo "jail=${jail}"
  echo "label=$(jail_label "$jail")"
  if ! fail2ban-client status "$jail" >/dev/null 2>&1; then
    echo "enabled=0"
    echo "currently_banned=0"
    echo "total_banned=0"
    echo "banned_list="
    echo "detail=jail not loaded"
    cmd_config_for "$jail"
    return 0
  fi
  raw="$(fail2ban-client status "$jail" 2>/dev/null || true)"
  currently="$(echo "$raw" | sed -n 's/.*Currently banned:\s*//p' | head -1 | tr -d '[:space:]')"
  total="$(echo "$raw" | sed -n 's/.*Total banned:\s*//p' | head -1 | tr -d '[:space:]')"
  currently_list="$(jail_banned_ips "$jail")"
  echo "enabled=1"
  echo "currently_banned=${currently:-0}"
  echo "total_banned=${total:-0}"
  echo "banned_list=${currently_list}"
  echo "detail=ok"
  cmd_config_for "$jail"
}

cmd_status() {
  need_f2b
  local jail="${1:-$DEFAULT_JAIL}"
  emit_jail_status "$jail"
}

cmd_status_all() {
  need_f2b
  local j
  echo "jails=${SIP_JAIL},${PORTAL_JAIL}"
  for j in $(known_jails); do
    echo "---"
    emit_jail_status "$j"
  done
}

cmd_banned() {
  need_f2b
  local jail="${1:-}"
  local j ip
  if [[ -n "$jail" ]]; then
    jail_banned_ips "$jail" | tr ' ' '\n' | sed '/^$/d' || true
    return 0
  fi
  for j in $(known_jails); do
    for ip in $(jail_banned_ips "$j"); do
      [[ -n "$ip" ]] && echo "${ip}|${j}"
    done
  done
}

cmd_unban() {
  local ip="${1:-}" jail="${2:-}"
  [[ -n "$ip" ]] || die "usage: unban <ip> [jail]"
  need_f2b
  local j ok=0
  if [[ -n "$jail" ]]; then
    fail2ban-client set "$jail" unbanip "$ip" >/dev/null 2>&1 && ok=1
  else
    for j in $(known_jails); do
      if fail2ban-client set "$j" unbanip "$ip" >/dev/null 2>&1; then
        ok=1
        echo "OK unbanned $ip from $j"
      fi
    done
    [[ "$ok" -eq 1 ]] && return 0
    die "IP not banned in known jails"
  fi
  [[ "$ok" -eq 1 ]] || die "unban failed"
  echo "OK unbanned $ip"
}

cmd_ban() {
  local ip="${1:-}" jail="${2:-$SIP_JAIL}"
  [[ -n "$ip" ]] || die "usage: ban <ip> [jail]"
  need_f2b
  case "$jail" in
    opensips-auth|onswitchopensips-portal) ;;
    *) die "jail must be opensips-auth or onswitchopensips-portal" ;;
  esac
  [[ "$ip" =~ ^[0-9a-fA-F:.]+$ ]] || die "invalid IP"
  fail2ban-client set "$jail" banip "$ip" >/dev/null
  echo "OK banned $ip in $jail"
}

cmd_ban_many() {
  local jail="${1:-}"
  shift || true
  [[ -n "$jail" ]] || die "usage: ban-many <jail> <ip> [ip...]"
  case "$jail" in
    opensips-auth|onswitchopensips-portal) ;;
    *) die "jail must be opensips-auth or onswitchopensips-portal" ;;
  esac
  need_f2b
  local ip ok=0 fail=0
  for ip in "$@"; do
    [[ -n "$ip" ]] || continue
    if [[ ! "$ip" =~ ^[0-9a-fA-F:.]+$ ]]; then
      echo "SKIP invalid $ip"
      fail=$((fail + 1))
      continue
    fi
    if fail2ban-client set "$jail" banip "$ip" >/dev/null 2>&1; then
      echo "OK banned $ip"
      ok=$((ok + 1))
    else
      echo "FAIL ban $ip"
      fail=$((fail + 1))
    fi
  done
  echo "OK ban-many jail=${jail} banned=${ok} failed=${fail}"
  # Exit 0 when at least one ban succeeded, or the list was empty of hard failures.
  [[ "$fail" -eq 0 || "$ok" -gt 0 ]]
}

cmd_unban_many() {
  local jail="" first="${1:-}"
  if [[ "$first" == "opensips-auth" || "$first" == "onswitchopensips-portal" ]]; then
    jail="$first"
    shift || true
  fi
  need_f2b
  local ip ok=0 fail=0 j
  for ip in "$@"; do
    [[ -n "$ip" ]] || continue
    if [[ ! "$ip" =~ ^[0-9a-fA-F:.]+$ ]]; then
      echo "SKIP invalid $ip"
      fail=$((fail + 1))
      continue
    fi
    local one=0
    if [[ -n "$jail" ]]; then
      if fail2ban-client set "$jail" unbanip "$ip" >/dev/null 2>&1; then
        echo "OK unbanned $ip from $jail"
        one=1
      fi
    else
      for j in $(known_jails); do
        if fail2ban-client set "$j" unbanip "$ip" >/dev/null 2>&1; then
          echo "OK unbanned $ip from $j"
          one=1
        fi
      done
    fi
    if [[ "$one" -eq 1 ]]; then
      ok=$((ok + 1))
    else
      echo "SKIP not banned $ip"
      fail=$((fail + 1))
    fi
  done
  echo "OK unban-many unbanned=${ok} skipped=${fail}"
  # Always succeed — “not currently banned” is a normal import outcome.
  return 0
}

cmd_config_for() {
  local jail="$1"
  local file maxretry findtime bantime enabled
  file="$(jail_file "$jail")"
  maxretry="$(read_kv maxretry "${file:-/dev/null}" 5)"
  findtime="$(read_kv findtime "${file:-/dev/null}" 10m)"
  bantime="$(read_kv bantime "${file:-/dev/null}" 1h)"
  enabled="$(read_kv enabled "${file:-/dev/null}" true)"
  echo "maxretry=${maxretry}"
  echo "findtime=${findtime}"
  echo "bantime=${bantime}"
  echo "jail_enabled=${enabled}"
  if [[ "$jail" == "$SIP_JAIL" ]]; then
    echo "sip_port=${SIP_PORT}"
    echo "filter_present=$([ -f "$SIP_FILTER" ] && echo 1 || echo 0)"
  else
    echo "filter_present=$([ -f "$PORTAL_FILTER" ] && echo 1 || echo 0)"
  fi
  echo "jail_file_present=$([ -n "$file" ] && [ -f "$file" ] && echo 1 || echo 0)"
}

cmd_config() {
  local jail="${1:-$DEFAULT_JAIL}"
  echo "jail=${jail}"
  cmd_config_for "$jail"
}

env_get() {
  local key="$1" file="/etc/onswitchopensips/onswitchopensips.env"
  [[ -r "$file" ]] || return 0
  sed -n "s/^${key}=//p" "$file" | head -1 | tr -d '\r' | sed -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//"
}

ensure_allow_file() {
  install -d -m 0755 /etc/onswitchopensips
  if [[ ! -f "$ALLOW_FILE" ]]; then
    cat >"$ALLOW_FILE" <<'EOF'
# Onswitchopensips permanent firewall allowlist (fail2ban ignoreip).
# One IPv4/IPv6 per line. These IPs are never auto-banned for SIP or portal.
# Remove a line (or use portal → Settings → Firewall) to restore normal bans.
EOF
    chmod 0644 "$ALLOW_FILE"
  fi
}

# Permanent allowlist IPs only (space-separated).
permanent_allow_ips() {
  ensure_allow_file
  local ips="" line
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="$(echo "$line" | sed 's/#.*//' | tr -d '[:space:]')"
    [[ -n "$line" ]] || continue
    if [[ "$line" =~ ^[0-9a-fA-F:.]+(/[0-9]{1,3})?$ ]]; then
      ips="$ips $line"
    fi
  done <"$ALLOW_FILE"
  echo "$ips" | tr ' ' '\n' | awk 'NF && !seen[$0]++' | sort | tr '\n' ' ' | sed 's/[[:space:]]*$//'
}

# Localhost + permanent allowlist (portal jail).
portal_ignore_ips() {
  local ips="127.0.0.1/8 ::1" ip
  for ip in $(hostname -I 2>/dev/null); do
    ips="$ips $ip"
  done
  ips="$ips $(permanent_allow_ips)"
  echo "$ips" | tr ' ' '\n' | awk 'NF && !seen[$0]++' | sort | tr '\n' ' ' | sed 's/[[:space:]]*$//'
}

# This host, active SIP peers/trunks/registered contacts, plus permanent allowlist — never ban these on SIP.
sip_ignore_ips() {
  local ips="127.0.0.1/8 ::1" ip host db_user db_pass db_name db_host cnf line base
  for ip in $(hostname -I 2>/dev/null); do
    ips="$ips $ip"
  done
  case "$ip" in
    ""|\$\$*|@@*) ;;
    *) ips="$ips $ip" ;;
  esac
  if [[ -x /usr/local/sbin/onswitchopensips-sip-peer-fw ]]; then
    while IFS= read -r line; do
      case "$line" in
        user=*|trunk=*)
          base="${line##* ips=}"
          base="${base%% ports=*}"
          for ip in ${base//,/ }; do
            [[ "$ip" =~ ^[0-9a-fA-F:.]+$ ]] && ips="$ips $ip"
          done
          ;;
      esac
    done < <(/usr/local/sbin/onswitchopensips-sip-peer-fw list 2>/dev/null || true)
  fi
  db_user="$(env_get DB_USERNAME)"
  [[ -n "$db_user" ]] || db_user="$(env_get DB_USER)"
  db_pass="$(env_get DB_PASSWORD)"
  db_name="$(env_get DB_DATABASE)"
  [[ -n "$db_name" ]] || db_name="$(env_get DB_NAME)"
  db_host="$(env_get DB_HOST)"
  [[ -n "$db_host" ]] || db_host="127.0.0.1"
  if [[ -n "$db_user" && -n "$db_name" ]]; then
    cnf="$(mktemp)"
    chmod 600 "$cnf"
    printf '[client]\nuser=%s\npassword=%s\nhost=%s\n' "$db_user" "$db_pass" "$db_host" >"$cnf"
    while read -r host; do
      [[ -n "$host" ]] || continue
      if [[ "$host" =~ ^[0-9a-fA-F:.]+$ ]]; then
        ips="$ips $host"
      else
        while read -r ip; do
          [[ -n "$ip" ]] && ips="$ips $ip"
        done < <(getent ahostsv4 "$host" 2>/dev/null | awk '{print $1}' | sort -u)
      fi
    done < <(mysql --defaults-extra-file="$cnf" -N -e "SELECT DISTINCT host FROM carrier_trunks WHERE status='active' AND host<>''" "$db_name" 2>/dev/null || true)
    while read -r host; do
      [[ -n "$host" ]] || continue
      for ip in ${host//,/ }; do
        ip="$(echo "$ip" | tr -d '[:space:]')"
        [[ "$ip" =~ ^[0-9a-fA-F:.]+$ ]] && ips="$ips $ip"
      done
    done < <(mysql --defaults-extra-file="$cnf" -N -e "SELECT s.sip_host FROM sip_accounts s LEFT JOIN customers c ON c.id=s.customer_id WHERE s.status='active' AND (c.id IS NULL OR LOWER(COALESCE(c.status,'active'))='active') AND LOWER(TRIM(COALESCE(s.sip_host,'dynamic'))) NOT IN ('','dynamic')" "$db_name" 2>/dev/null || true)
    while read -r host; do
      [[ -n "$host" && "$host" =~ ^[0-9a-fA-F:.]+$ ]] && ips="$ips $host"
    done < <(mysql --defaults-extra-file="$cnf" -N -e "SELECT e.ip_address FROM ip_endpoints e LEFT JOIN customers c ON c.id=e.customer_id WHERE e.status='active' AND (c.id IS NULL OR LOWER(COALESCE(c.status,'active'))='active')" "$db_name" 2>/dev/null || true)
    rm -f "$cnf"
  fi
  ips="$ips $(permanent_allow_ips)"
  echo "$ips" | tr ' ' '\n' | awk 'NF && !seen[$0]++' | sort | tr '\n' ' ' | sed 's/[[:space:]]*$//'
}

rewrite_jails_with_allowlist() {
  local maxretry findtime bantime enabled
  maxretry="$(read_kv maxretry "$SIP_JAIL_FILE" 5)"
  findtime="$(read_kv findtime "$SIP_JAIL_FILE" 10m)"
  bantime="$(read_kv bantime "$SIP_JAIL_FILE" 1h)"
  enabled="$(read_kv enabled "$SIP_JAIL_FILE" true)"
  write_sip_jail "$maxretry" "$findtime" "$bantime" "$enabled"
  if [[ -f "$PORTAL_FILTER" ]]; then
    maxretry="$(read_kv maxretry "$PORTAL_JAIL_FILE" 5)"
    findtime="$(read_kv findtime "$PORTAL_JAIL_FILE" 10m)"
    bantime="$(read_kv bantime "$PORTAL_JAIL_FILE" 1h)"
    enabled="$(read_kv enabled "$PORTAL_JAIL_FILE" true)"
    write_portal_jail "$maxretry" "$findtime" "$bantime" "$enabled"
  fi
  fail2ban-client reload >/dev/null 2>&1 || systemctl reload fail2ban >/dev/null 2>&1 || true
}

emit_inv() {
  local kind="$1" ip="$2" source="$3" label="$4"
  [[ -n "$ip" ]] || return 0
  echo "kind=${kind}"
  echo "ip=${ip}"
  echo "source=${source}"
  echo "label=${label}"
  echo "---"
}

cmd_inventory() {
  local ip jail src f base ips line host
  local -A blocked_now=()
  local ufw_bin ipt_bin comment action
  echo "detail=ok"
  echo "---"
  ufw_bin="$(command -v ufw || true)"
  [[ -x /usr/sbin/ufw ]] && ufw_bin=/usr/sbin/ufw
  if [[ -n "$ufw_bin" ]]; then
    while IFS= read -r line; do
      if [[ "$line" =~ 5060.*(ALLOW|DENY)[[:space:]]+(IN[[:space:]]+)?([0-9a-fA-F:.]+) ]]; then
        action="${BASH_REMATCH[1]}"
        ip="${BASH_REMATCH[3]}"
        [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || "$ip" =~ : ]] || continue
        comment=""
        [[ "$line" =~ \#[[:space:]]*(.*)$ ]] && comment="${BASH_REMATCH[1]}"
        if [[ "$action" == "DENY" ]]; then
          blocked_now["$ip"]=1
          emit_inv block "$ip" ufw "${comment:-UFW SIP deny}"
        fi
      fi
    done < <("$ufw_bin" status 2>/dev/null || true)
  fi
  ipt_bin="$(command -v iptables || true)"
  [[ -x /usr/sbin/iptables ]] && ipt_bin=/usr/sbin/iptables
  if [[ -n "$ipt_bin" ]]; then
    while IFS= read -r spec; do
      ip="$(echo "$spec" | sed -n 's/.* -s \([^ ]*\).*/\1/p')"
      [[ "$ip" =~ ^[0-9a-fA-F:.]+$ ]] || continue
      if [[ "$spec" == *onswitchopensips-deny-disabled* ]]; then
        blocked_now["$ip"]=1
        emit_inv block "$ip" disabled "Inactive user / SIP user"
      elif [[ "$spec" == *onswitchopensips-asr:* ]]; then
        blocked_now["$ip"]=1
        emit_inv block "$ip" asr "ASR cool-down DENY"
      fi
    done < <("$ipt_bin" -S INPUT 2>/dev/null | grep -E 'DROP|REJECT' | grep -E 'dport 5060' || true)
  fi
  for jail in $(known_jails); do
    for ip in $(jail_banned_ips "$jail"); do
      blocked_now["$ip"]=1
      emit_inv block "$ip" "fail2ban:${jail}" "$(jail_label "$jail")"
    done
  done
  for ip in $(permanent_allow_ips); do
    [[ -n "${blocked_now[$ip]:-}" ]] && continue
    emit_inv allow "$ip" permanent "Permanent allow"
  done
  for ip in $(sip_ignore_ips); do
    case "$ip" in
      127.0.0.1/8|::1|127.0.0.1) continue ;;
    esac
    [[ -n "${blocked_now[$ip]:-}" ]] && continue
    emit_inv allow "$ip" ignoreip "Never auto-banned"
  done
  if [[ -x /usr/local/sbin/onswitchopensips-sip-peer-fw ]]; then
    while IFS= read -r line; do
      case "$line" in
        user=*)
          base="${line#user=}"
          base="${base%% ips=*}"
          ips="${line##* ips=}"
          ips="${ips%% ports=*}"
          for ip in ${ips//,/ }; do
            [[ -n "${blocked_now[$ip]:-}" ]] && continue
            emit_inv allow "$ip" "peer:${base}" "SIP peer ${base}"
          done
          ;;
        trunk=*)
          base="${line#trunk=}"
          base="${base%% ips=*}"
          ips="${line##* ips=}"
          ips="${ips%% ports=*}"
          for ip in ${ips//,/ }; do
            [[ -n "${blocked_now[$ip]:-}" ]] && continue
            emit_inv allow "$ip" "trunk:${base}" "SIP trunk ${base}"
          done
          ;;
      esac
    done < <(/usr/local/sbin/onswitchopensips-sip-peer-fw list 2>/dev/null || true)
  fi
  if [[ -n "$ufw_bin" ]]; then
    while IFS= read -r line; do
      if [[ "$line" =~ 5060.*(ALLOW)[[:space:]]+(IN[[:space:]]+)?([0-9a-fA-F:.]+) ]]; then
        ip="${BASH_REMATCH[3]}"
        [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ || "$ip" =~ : ]] || continue
        [[ -n "${blocked_now[$ip]:-}" ]] && continue
        comment=""
        [[ "$line" =~ \#[[:space:]]*(.*)$ ]] && comment="${BASH_REMATCH[1]}"
        emit_inv allow "$ip" ufw "${comment:-UFW SIP allow}"
      fi
    done < <("$ufw_bin" status 2>/dev/null || true)
  fi
}

cmd_allow_list() {
  ensure_allow_file
  local ips count=0
  ips="$(permanent_allow_ips)"
  echo "allow_file=${ALLOW_FILE}"
  echo "allow_list=${ips}"
  for ip in $ips; do
    echo "ip=${ip}"
    count=$((count + 1))
  done
  echo "count=${count}"
  echo "detail=ok"
}

cmd_allow_add() {
  local ip="${1:-}"
  [[ -n "$ip" ]] || die "usage: allow-add <ip>"
  [[ "$ip" =~ ^[0-9a-fA-F:.]+(/[0-9]{1,3})?$ ]] || die "invalid IP"
  ensure_allow_file
  if grep -E "^[[:space:]]*${ip//./\\.}([[:space:]]|$)" "$ALLOW_FILE" >/dev/null 2>&1; then
    echo "ok=1"
    echo "detail=Already on permanent allowlist: ${ip}"
    return 0
  fi
  printf '%s\n' "$ip" >>"$ALLOW_FILE"
  # If currently banned, lift so traffic works immediately.
  fail2ban-client set "$SIP_JAIL" unbanip "$ip" >/dev/null 2>&1 || true
  fail2ban-client set "$PORTAL_JAIL" unbanip "$ip" >/dev/null 2>&1 || true
  rewrite_jails_with_allowlist
  echo "ok=1"
  echo "detail=Added permanent allow IP ${ip} (SIP + portal ignore until removed)"
}

cmd_allow_remove() {
  local ip="${1:-}" tmp
  [[ -n "$ip" ]] || die "usage: allow-remove <ip>"
  [[ "$ip" =~ ^[0-9a-fA-F:.]+(/[0-9]{1,3})?$ ]] || die "invalid IP"
  ensure_allow_file
  tmp="$(mktemp)"
  awk -v target="$ip" '
    {
      line=$0
      gsub(/#.*/, "", line)
      gsub(/[[:space:]]/, "", line)
      if (line == target) next
      print $0
    }
  ' "$ALLOW_FILE" >"$tmp"
  mv "$tmp" "$ALLOW_FILE"
  chmod 0644 "$ALLOW_FILE"
  rewrite_jails_with_allowlist
  echo "ok=1"
  echo "detail=Removed permanent allow IP ${ip} - normal ban rules apply again"
}
write_sip_jail() {
  local maxretry="$1" findtime="$2" bantime="$3" enabled="$4"
  local dest="${5:-$SIP_JAIL_FILE}"
  local ignore
  ignore="$(sip_ignore_ips)"
  mkdir -p "$(dirname "$SIP_AUTH_LOG")"
  touch "$SIP_AUTH_LOG"
  chown syslog:opensips "$SIP_AUTH_LOG" 2>/dev/null || true
  chmod 0640 "$SIP_AUTH_LOG" 2>/dev/null || true
  cat >"$dest" <<EOF
# Managed by Onswitchopensips (portal Firewall / deploy)
# OpenSIPS / portal SIP auth warnings + onswitchopensips-sip syslog.
[opensips-auth]
enabled  = ${enabled}
filter   = opensips-auth
port     = ${SIP_PORT}
protocol = udp,tcp
backend  = auto
logpath  = ${SIP_AUTH_LOG}
           /var/log/auth.log
maxretry = ${maxretry}
findtime = ${findtime}
bantime  = ${bantime}
ignoreip = ${ignore}
usedns   = no
# Drop banned hosts on SIP switch port ${SIP_PORT} (UDP+TCP) — blocks unauthorized SIP traffic.
action   = %(action_)s
banaction = iptables-multiport
EOF
  if [[ "$dest" == "$SIP_JAIL_FILE" ]]; then
    chmod 0644 "$SIP_JAIL_FILE"
  fi
}

cmd_ensure_sip() {
  systemctl enable fail2ban >/dev/null 2>&1 || true
  systemctl start fail2ban >/dev/null 2>&1 || true
  need_f2b
  local maxretry findtime bantime enabled tmp
  maxretry="$(read_kv maxretry "$SIP_JAIL_FILE" 5)"
  findtime="$(read_kv findtime "$SIP_JAIL_FILE" 10m)"
  bantime="$(read_kv bantime "$SIP_JAIL_FILE" 24h)"
  enabled="$(read_kv enabled "$SIP_JAIL_FILE" true)"
  # Stock installer used a 1 hour ban and watched OpenSIPS, which is not running.
  if [[ -f "$SIP_JAIL_FILE" ]] && grep -q 'opensips.service' "$SIP_JAIL_FILE" && [[ "$bantime" == "1h" ]]; then
    bantime="24h"
  fi
  tmp="$(mktemp)"
  write_sip_jail "$maxretry" "$findtime" "$bantime" "$enabled" "$tmp"
  if [[ -f "$SIP_JAIL_FILE" ]] && cmp -s "$tmp" "$SIP_JAIL_FILE"; then
    rm -f "$tmp"
    echo "OK sip jail unchanged"
    return 0
  fi
  install -m 0644 "$tmp" "$SIP_JAIL_FILE"
  rm -f "$tmp"
  fail2ban-client reload opensips-auth >/dev/null 2>&1 || fail2ban-client reload >/dev/null 2>&1 || systemctl reload fail2ban
  echo "OK sip jail updated bantime=${bantime}"
}

write_portal_jail() {
  local maxretry="$1" findtime="$2" bantime="$3" enabled="$4"
  local ignore
  ignore="$(portal_ignore_ips)"
  cat >"$PORTAL_JAIL_FILE" <<EOF
# Managed by Onswitchopensips (portal Firewall / deploy)
[onswitchopensips-portal]
enabled  = ${enabled}
filter   = onswitchopensips-portal
port     = http,https
protocol = tcp
backend  = systemd
journalmatch = SYSLOG_IDENTIFIER=onswitchopensips-portal
maxretry = ${maxretry}
findtime = ${findtime}
bantime  = ${bantime}
ignoreip = ${ignore}
action   = %(action_)s
EOF
  chmod 0644 "$PORTAL_JAIL_FILE"
}

apply_live_jail() {
  local jail="$1" maxretry="$2" findtime="$3" bantime="$4" refresh_bans="${5:-0}"
  need_f2b
  local ft_sec bt_sec
  ft_sec="$(to_seconds "$findtime")" || return 0
  bt_sec="$(to_seconds "$bantime")" || return 0
  (( bt_sec >= 60 )) || bt_sec=60
  if fail2ban-client status "$jail" >/dev/null 2>&1; then
    fail2ban-client set "$jail" maxretry "$maxretry" >/dev/null 2>&1 || true
    fail2ban-client set "$jail" findtime "$ft_sec" >/dev/null 2>&1 || true
    fail2ban-client set "$jail" bantime "$bt_sec" >/dev/null 2>&1 || true
    if [[ "$refresh_bans" == "1" ]]; then
      local ip
      while read -r ip; do
        [[ -n "$ip" ]] || continue
        fail2ban-client set "$jail" unbanip "$ip" >/dev/null 2>&1 || true
        fail2ban-client set "$jail" banip "$ip" >/dev/null 2>&1 || true
      done < <(cmd_banned "$jail" || true)
    fi
  fi
}

cmd_set_config() {
  local jail="$DEFAULT_JAIL"
  local maxretry findtime bantime enabled old_bantime file
  local arg
  # optional jail= first
  for arg in "$@"; do
    case "$arg" in
      jail=*) jail="${arg#jail=}" ;;
    esac
  done
  case "$jail" in
    opensips-auth|onswitchopensips-portal) ;;
    *) die "jail must be opensips-auth or onswitchopensips-portal" ;;
  esac
  file="$(jail_file "$jail")"
  maxretry="$(read_kv maxretry "$file" 5)"
  findtime="$(read_kv findtime "$file" 10m)"
  bantime="$(read_kv bantime "$file" 1h)"
  old_bantime="$bantime"
  enabled="$(read_kv enabled "$file" true)"
  for arg in "$@"; do
    case "$arg" in
      jail=*) ;;
      maxretry=*) maxretry="${arg#maxretry=}" ;;
      findtime=*) findtime="${arg#findtime=}" ;;
      bantime=*)  bantime="${arg#bantime=}" ;;
      enabled=*)  enabled="${arg#enabled=}" ;;
      *) die "unknown setting: $arg" ;;
    esac
  done
  [[ "$maxretry" =~ ^[0-9]+$ ]] && (( maxretry >= 1 && maxretry <= 100 )) || die "maxretry must be 1-100"
  [[ "$findtime" =~ ^[0-9]+[smhd]?$ ]] || die "invalid findtime"
  [[ "$bantime" =~ ^[0-9]+[smhd]?$ ]] || die "invalid bantime (use e.g. 30m, 1h, 24h — not permanent)"
  local bt_sec
  bt_sec="$(to_seconds "$bantime")" || die "invalid bantime"
  (( bt_sec >= 60 && bt_sec <= 2592000 )) || die "bantime must be between 60s and 30d"
  case "$enabled" in true|false|1|0|yes|no) ;; *) die "enabled must be true/false" ;; esac
  if [[ "$jail" == "$SIP_JAIL" ]]; then
    [[ -f "$SIP_FILTER" ]] || die "filter missing: $SIP_FILTER"
    write_sip_jail "$maxretry" "$findtime" "$bantime" "$enabled"
  else
    [[ -f "$PORTAL_FILTER" ]] || die "filter missing: $PORTAL_FILTER (run deploy/fix-portal-firewall.sh)"
    write_portal_jail "$maxretry" "$findtime" "$bantime" "$enabled"
  fi
  fail2ban-client reload >/dev/null 2>&1 || systemctl reload fail2ban >/dev/null 2>&1 || systemctl restart fail2ban
  sleep 1
  local refresh=0
  [[ "$bantime" != "$old_bantime" ]] && refresh=1
  apply_live_jail "$jail" "$maxretry" "$findtime" "$bantime" "$refresh"
  echo "OK config saved jail=${jail} (bantime=${bantime}, auto-unban enabled)"
  cmd_config "$jail"
}

cmd_reload() {
  need_f2b
  fail2ban-client reload >/dev/null 2>&1 || systemctl reload fail2ban
  echo "OK reloaded"
}

cmd_ip_log() {
  local ip="${1:-}"
  [[ -n "$ip" ]] || die "usage: ip-log <ip>"
  {
    grep -F "$ip" "$SIP_AUTH_LOG" 2>/dev/null \
      | grep -iE 'auth failure|find user|auth failed' \
      | tail -n 20 || true
    grep -F "onswitchopensips-sip" /var/log/auth.log 2>/dev/null \
      | grep -F "$ip" \
      | tail -n 20 || true
    journalctl -u opensips --no-pager -n 400 2>/dev/null \
      | grep -F "$ip" \
      | grep -iE 'auth failed|REGISTER|INVITE|Forbidden|Unauthorized' \
      | tail -n 10 || true
    journalctl -t onswitchopensips-portal --no-pager -n 400 2>/dev/null \
      | grep -F "$ip" \
      | tail -n 20 || true
    journalctl --identifier=onswitchopensips-portal --no-pager -n 400 2>/dev/null \
      | grep -F "$ip" \
      | tail -n 20 || true
  } | awk 'NF' | tail -n 40 || true
}

cmd_geo() {
  local ip="${1:-}"
  [[ -n "$ip" ]] || die "usage: geo <ip>"
  local raw country code city isp
  country=""; code=""; city=""; isp=""
  raw="$(curl -fsSL --max-time 3 "http://ip-api.com/json/${ip}?fields=status,country,countryCode,city,isp" 2>/dev/null || true)"
  if [[ -n "$raw" ]] && echo "$raw" | grep -q '"status":"success"'; then
    country="$(echo "$raw" | sed -n 's/.*"country":"\([^"]*\)".*/\1/p' | head -1)"
    code="$(echo "$raw" | sed -n 's/.*"countryCode":"\([^"]*\)".*/\1/p' | head -1)"
    city="$(echo "$raw" | sed -n 's/.*"city":"\([^"]*\)".*/\1/p' | head -1)"
    isp="$(echo "$raw" | sed -n 's/.*"isp":"\([^"]*\)".*/\1/p' | head -1)"
  fi
  if [[ -z "$country" ]]; then
    raw="$(curl -fsSL --max-time 3 "https://ipwho.is/${ip}" 2>/dev/null || true)"
    if [[ -n "$raw" ]] && echo "$raw" | grep -q '"success":true'; then
      country="$(echo "$raw" | sed -n 's/.*"country":"\([^"]*\)".*/\1/p' | head -1)"
      code="$(echo "$raw" | sed -n 's/.*"country_code":"\([^"]*\)".*/\1/p' | head -1)"
      city="$(echo "$raw" | sed -n 's/.*"city":"\([^"]*\)".*/\1/p' | head -1)"
    fi
  fi
  echo "ip=${ip}"
  echo "country=${country:-Unknown}"
  echo "countryCode=${code:-}"
  echo "city=${city:-}"
  echo "isp=${isp:-}"
}

case "${1:-}" in
  status-all) shift; cmd_status_all "$@" ;;
  status)     shift; cmd_status "$@" ;;
  banned)     shift; cmd_banned "$@" ;;
  unban)      shift; cmd_unban "$@" ;;
  ban)        shift; cmd_ban "$@" ;;
  ban-many)   shift; cmd_ban_many "$@" ;;
  unban-many) shift; cmd_unban_many "$@" ;;
  config)     shift; cmd_config "$@" ;;
  set-config) shift; cmd_set_config "$@" ;;
  reload)     shift; cmd_reload "$@" ;;
  ensure-sip) shift; cmd_ensure_sip "$@" ;;
  ip-log)     shift; cmd_ip_log "$@" ;;
  geo)        shift; cmd_geo "$@" ;;
  allow-list) shift; cmd_allow_list "$@" ;;
  allow-add)  shift; cmd_allow_add "$@" ;;
  allow-remove) shift; cmd_allow_remove "$@" ;;
  inventory)  shift; cmd_inventory "$@" ;;
  *)
    echo "usage: $0 {status-all|status|banned|unban|ban|ban-many|unban-many|config|set-config|reload|ensure-sip|ip-log|geo|allow-list|allow-add|allow-remove|inventory}" >&2
    exit 2
    ;;
esac
