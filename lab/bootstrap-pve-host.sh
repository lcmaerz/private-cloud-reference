#!/usr/bin/env bash
# bootstrap-pve-host.sh: host-admin bootstrap for a Proxmox VE 9.x host (RFC-001 Rev 1.2.1).
#
# Runs as root on the PVE host. Normally started from the workstation with
# lab/push-stage.sh, which passes the settings below as environment variables.
# Every stage is idempotent and can be re-run.
#
#   bootstrap-pve-host.sh wg-oob   Plane 1 tunnel: wg-oob on udp/$WG_OOB_PORT
#   bootstrap-pve-host.sh firewall          Host firewall split (E-01) with a timed rollback
#   bootstrap-pve-host.sh firewall-confirm  Keep the firewall: cancel the pending rollback
#   bootstrap-pve-host.sh status   Show what the stages have set up
#
# Settings (environment):
#   WG_OOB_ADDR          10.90.253.1/24 (site A) or 10.90.253.2/24 (site B)   required for wg-oob
#   OPERATOR_WG_PUBKEY   the workstation's wg-oob public key                  required for wg-oob
#   OPERATOR_WG_IP       default 10.90.253.10
#   WG_OOB_PORT          default 51821 (ASM-02); push-stage.sh passes SITE_*_WG_OOB_PORT
#   WAN_IF               firewall: WAN-facing interface, default: the default route's device
#   FW_ROLLBACK_SECS     firewall: seconds until the automatic rollback, default 600
#   FW_TAILSCALE_TEMP    firewall: 1 (default) keeps tailscale0 and udp/41641 open until
#                        the tailscaled-off card; 0 drops them, which also makes any
#                        tailscale serve domain on the host unreachable
#
# wg-oob rollback: systemctl disable --now wg-quick@wg-oob
# firewall rollback: automatic unless firewall-confirm runs in time; manual:
#   bash /root/cloud-ref/firewall/backup-<ts>/rollback.sh
set -euo pipefail

WG_OOB_IF="wg-oob"
WG_OOB_PORT="${WG_OOB_PORT:-51821}"
WG_OOB_ADDR="${WG_OOB_ADDR:-}"
OPERATOR_WG_PUBKEY="${OPERATOR_WG_PUBKEY:-}"
OPERATOR_WG_IP="${OPERATOR_WG_IP:-10.90.253.10}"
FW_ROLLBACK_SECS="${FW_ROLLBACK_SECS:-600}"
FW_TAILSCALE_TEMP="${FW_TAILSCALE_TEMP:-1}"
FW_STATE_DIR="/root/cloud-ref/firewall"
FW_ROLLBACK_UNIT="cloud-ref-fw-rollback"
FW_MARKER="# Managed by bootstrap-pve-host.sh (stage firewall)"
WG_DIR="/etc/wireguard"
KEY_FILE="$WG_DIR/$WG_OOB_IF.key"
CONF_FILE="$WG_DIR/$WG_OOB_IF.conf"

log() { printf '[%s] %s\n' "$1" "$2"; }
die() { log FAIL "$1" >&2; exit 1; }

usage() {
  cat <<'EOF'
usage: bootstrap-pve-host.sh <stage>

  wg-oob             Plane 1 tunnel: wg-oob on udp/WG_OOB_PORT, default 51821 (needs WG_OOB_ADDR, OPERATOR_WG_PUBKEY)
  firewall           Host firewall split (E-01); rolls back after FW_ROLLBACK_SECS unless confirmed
  firewall-confirm   Keep the firewall: cancel the pending rollback
  status             Show what the stages have set up
EOF
}

require_root() { [[ $EUID -eq 0 ]] || die "run as root on the PVE host (sudo for non-root users)"; }

require_pve() {
  command -v pveversion >/dev/null 2>&1 || die "pveversion not found: this is not a Proxmox VE host"
  local major
  major=$(pveversion | sed -n 's#^pve-manager/\([0-9][0-9]*\)\..*#\1#p')
  [[ "${major:-0}" -ge 9 ]] || die "expected Proxmox VE 9.x, found: $(pveversion)"
}

# A WireGuard key is 32 bytes in base64: 43 characters, the last one limited, then '='.
valid_key() { [[ "$1" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$ ]]; }

site_name() {
  case "${WG_OOB_ADDR%/*}" in
    10.90.253.1) echo "site-a" ;;
    10.90.253.2) echo "site-b" ;;
    *) echo "<site>" ;;
  esac
}

# The host is filtered only when the datacenter firewall is on AND the node's host.fw
# does not say enable: 0 (a missing host.fw or a missing enable line means on).
host_firewall_active() {
  command -v pve-firewall >/dev/null 2>&1 || return 1
  pve-firewall status 2>/dev/null | grep -qi 'status: enabled' || return 1
  local host_fw
  host_fw="/etc/pve/nodes/$(hostname -s)/host.fw"
  [[ -f "$host_fw" ]] || return 0
  # The firewall stage's own host.fw already carries the wg-oob rules.
  ! grep -qxF "$FW_MARKER" "$host_fw" || return 1
  ! sed -n '/^\[OPTIONS\]/,/^\[/p' "$host_fw" | grep -Eq '^[[:space:]]*enable:[[:space:]]*0'
}

firewall_note() {
  if host_firewall_active; then
    cat <<EOF
[WARN] The Proxmox firewall is enabled on this host and will block the tunnel until the
       firewall-split card is done. In the meantime add these lines under [RULES] in
       /etc/pve/nodes/$(hostname -s)/host.fw (use your WAN-facing bridge if it isn't vmbr0):
         IN ACCEPT -i vmbr0 -p udp -dport $WG_OOB_PORT
         IN ACCEPT -i $WG_OOB_IF -source $OPERATOR_WG_IP -p tcp -dport 8006
         IN ACCEPT -i $WG_OOB_IF -source $OPERATOR_WG_IP -p tcp -dport 22
EOF
  fi
}

stage_wg_oob() {
  require_root
  require_pve
  [[ "$WG_OOB_ADDR" =~ ^10\.90\.253\.[0-9]{1,3}/24$ ]] \
    || die "WG_OOB_ADDR must be 10.90.253.x/24 (got '${WG_OOB_ADDR}')"
  valid_key "$OPERATOR_WG_PUBKEY" \
    || die "OPERATOR_WG_PUBKEY is missing or not a WireGuard public key"
  [[ "$WG_OOB_PORT" =~ ^[0-9]{1,5}$ ]] && (( WG_OOB_PORT >= 1 && WG_OOB_PORT <= 65535 )) \
    || die "WG_OOB_PORT must be 1-65535 (got '${WG_OOB_PORT}')"

  # The kernel module ships with the PVE kernel; only the userspace tools are needed.
  if ! command -v wg >/dev/null 2>&1; then
    log INFO "installing wireguard-tools"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends wireguard-tools >/dev/null
  fi
  modprobe wireguard || die "wireguard kernel module not available"

  # The port must be free unless wg-oob itself already holds it: checked on the first run
  # and whenever the configured port changes.
  local current_port=""
  if ip link show "$WG_OOB_IF" >/dev/null 2>&1; then
    current_port=$(wg show "$WG_OOB_IF" listen-port 2>/dev/null || true)
  fi
  if [[ "$current_port" != "$WG_OOB_PORT" ]]; then
    if ss -Hulpn "sport = :$WG_OOB_PORT" | grep -q .; then
      die "udp/$WG_OOB_PORT is already in use: $(ss -Hulpn "sport = :$WG_OOB_PORT"); pick another port in .env"
    fi
    [[ -n "$current_port" ]] \
      && log INFO "moving $WG_OOB_IF from udp/$current_port to udp/$WG_OOB_PORT: update the router forward, host.fw and workstation endpoint to match"
  fi

  # First run only: nothing else may route the Plane 1 range.
  if [[ -z "$current_port" ]]; then
    local covering
    covering=$(ip -4 route show match "$OPERATOR_WG_IP" | grep -v '^default' || true)
    if [[ -n "$covering" ]]; then
      log WARN "a route already covers $OPERATOR_WG_IP and may shadow the tunnel: $covering"
    fi
  fi

  # Key pair: generated here; the private key never leaves the host.
  install -d -m 700 "$WG_DIR"
  if [[ ! -s "$KEY_FILE" ]]; then
    (umask 077 && wg genkey > "$KEY_FILE")
    log OK "generated host key $KEY_FILE"
  fi
  chmod 600 "$KEY_FILE"
  local host_pub
  host_pub=$(wg pubkey < "$KEY_FILE")

  # Config: PostUp loads the private key, so the config file holds no secret.
  local tmp changed=0
  tmp=$(mktemp)
  cat > "$tmp" <<EOF
# Managed by bootstrap-pve-host.sh (stage wg-oob). Plane 1: hypervisor management only.
[Interface]
Address = $WG_OOB_ADDR
ListenPort = $WG_OOB_PORT
PostUp = wg set %i private-key $KEY_FILE

[Peer]
# operator workstation
PublicKey = $OPERATOR_WG_PUBKEY
AllowedIPs = $OPERATOR_WG_IP/32
EOF
  if ! cmp -s "$tmp" "$CONF_FILE"; then
    install -m 600 "$tmp" "$CONF_FILE"
    changed=1
    log OK "wrote $CONF_FILE"
  fi
  rm -f "$tmp"

  systemctl enable "wg-quick@$WG_OOB_IF" >/dev/null 2>&1
  if systemctl is-active --quiet "wg-quick@$WG_OOB_IF"; then
    if [[ $changed -eq 1 ]]; then
      log INFO "config changed; restarting wg-quick@$WG_OOB_IF (an open wg-oob session drops briefly)"
      systemctl restart "wg-quick@$WG_OOB_IF"
    fi
  else
    systemctl start "wg-quick@$WG_OOB_IF"
  fi

  # Check what is actually running, not just the unit state.
  [[ "$(wg show "$WG_OOB_IF" listen-port)" == "$WG_OOB_PORT" ]] \
    || die "$WG_OOB_IF is not listening on udp/$WG_OOB_PORT"
  [[ "$(wg show "$WG_OOB_IF" public-key)" == "$host_pub" ]] \
    || die "$WG_OOB_IF is not using $KEY_FILE"
  wg show "$WG_OOB_IF" peers | grep -qx "$OPERATOR_WG_PUBKEY" \
    || die "$WG_OOB_IF does not have the operator peer"
  ip -4 addr show dev "$WG_OOB_IF" | grep -q "inet ${WG_OOB_ADDR%/*}/" \
    || die "$WG_OOB_IF does not carry ${WG_OOB_ADDR}"

  firewall_note
  cat <<EOF
[OK] $WG_OOB_IF is up on udp/$WG_OOB_PORT as ${WG_OOB_ADDR%/*}

Host public key for the workstation's [Peer] entry ($(site_name)):
  $host_pub

Next: forward udp/$WG_OOB_PORT to this host if it sits behind a router, add the peer on
the workstation, then run lab/verify/wg-oob-check.sh $(site_name). Keep Tailscale until
that check passes.
EOF
}

# --- firewall: host firewall split (Rev 1.2.1, E-01) ----------------------------------
# PVE's own firewall owns everything addressed to the host. The datacenter-wide built-in
# management allows are narrowed to the operator (local_network alias + management IPSet),
# and host.fw accepts only the wg-oob port from the WAN side plus :8006/:22 from the operator
# on wg-oob. pveproxy listens on all addresses (so localhost consumers keep working) and
# refuses everyone but loopback and the operator as a second layer.
#
# Every apply backs up the three files and arms a transient systemd timer that restores
# them after FW_ROLLBACK_SECS. Only firewall-confirm, run after the workstation checks pass,
# cancels it. Files on /etc/pve (pmxcfs) are written with cat, never cp -p or install.

wan_if() { ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}'; }

fw_write() { # dest content-file: pmxcfs refuses chmod/chown, so write content only
  cat "$2" > "$1"
}

# A file is ours if it carries the marker. Otherwise it may only hold [OPTIONS] with an
# enable line, or (host.fw) be disabled, so we never silently replace live rules.
fw_cluster_ok() {
  [[ -e "$1" ]] || return 0
  grep -qxF "$FW_MARKER" "$1" && return 0
  ! grep -vE '^[[:space:]]*(#.*)?$|^\[OPTIONS\][[:space:]]*$|^[[:space:]]*enable:[[:space:]]*[01][[:space:]]*$' "$1" | grep -q .
}
fw_host_ok() {
  [[ -e "$1" ]] || return 0
  grep -qxF "$FW_MARKER" "$1" && return 0
  sed -n '/^\[OPTIONS\]/,/^\[/p' "$1" | grep -Eq '^[[:space:]]*enable:[[:space:]]*0'
}

stage_firewall() {
  require_root
  require_pve
  ip link show "$WG_OOB_IF" >/dev/null 2>&1 || die "$WG_OOB_IF is not up: run the wg-oob stage first"
  [[ "$(wg show "$WG_OOB_IF" listen-port)" == "$WG_OOB_PORT" ]] \
    || die "$WG_OOB_IF listens on udp/$(wg show "$WG_OOB_IF" listen-port), not udp/$WG_OOB_PORT: pass the same port as the wg-oob stage"
  systemctl cat proxmox-firewall.service >/dev/null 2>&1 || die "proxmox-firewall (nftables backend) is not installed"
  [[ "$FW_ROLLBACK_SECS" =~ ^[0-9]+$ ]] && (( FW_ROLLBACK_SECS >= 60 )) \
    || die "FW_ROLLBACK_SECS must be at least 60 (got '$FW_ROLLBACK_SECS')"
  if systemctl is-active --quiet "$FW_ROLLBACK_UNIT.timer"; then
    die "a rollback is already pending: run firewall-confirm or wait for it to fire"
  fi

  local wan node cluster_fw host_fw proxy_cfg ts backup tmp
  wan=${WAN_IF:-$(wan_if)}
  [[ -n "$wan" ]] && ip link show "$wan" >/dev/null 2>&1 || die "cannot find the WAN interface: set WAN_IF"
  node=$(hostname -s)
  [[ -d "/etc/pve/nodes/$node" ]] || die "/etc/pve/nodes/$node not found: node name differs from hostname -s"
  cluster_fw=/etc/pve/firewall/cluster.fw
  host_fw=/etc/pve/nodes/$node/host.fw
  proxy_cfg=/etc/default/pveproxy

  fw_cluster_ok "$cluster_fw" \
    || die "$cluster_fw has content this stage would replace (aliases, IP sets, groups or rules): merge by hand"
  fw_host_ok "$host_fw" \
    || die "$host_fw is enabled and not managed by this stage: merge its rules by hand first"

  # Backup and rollback script first, so the timer can always undo what follows.
  ts=$(date -u +%Y%m%dT%H%M%SZ)
  backup="$FW_STATE_DIR/backup-$ts"
  install -d -m 700 "$backup"
  local f name
  for f in "$cluster_fw" "$host_fw" "$proxy_cfg"; do
    name=$(basename "$f")
    if [[ -e "$f" ]]; then cat "$f" > "$backup/$name"; else : > "$backup/$name.absent"; fi
  done
  cat > "$backup/rollback.sh" <<ROLLBACK
#!/bin/bash
# Restores the files the firewall stage replaced at $ts.
set -u
b="$backup"
restore() { # dest name
  if [ -e "\$b/\$2" ]; then cat "\$b/\$2" > "\$1"; elif [ -e "\$b/\$2.absent" ]; then rm -f "\$1"; fi
}
restore "$cluster_fw" cluster.fw
restore "$host_fw" host.fw
restore "$proxy_cfg" pveproxy
systemctl restart pveproxy
pve-firewall restart
systemctl restart proxmox-firewall
logger -t cloud-ref "firewall stage rolled back to \$b"
echo "\$b" > "$FW_STATE_DIR/last-rollback"
ROLLBACK
  chmod 700 "$backup/rollback.sh"
  systemctl reset-failed "$FW_ROLLBACK_UNIT.timer" "$FW_ROLLBACK_UNIT.service" >/dev/null 2>&1 || true
  systemd-run --quiet --unit="$FW_ROLLBACK_UNIT" --on-active="${FW_ROLLBACK_SECS}s" \
    --timer-property=AccuracySec=1s /bin/bash "$backup/rollback.sh" \
    || die "could not arm the rollback timer; nothing changed"
  log OK "rollback armed: fires in ${FW_ROLLBACK_SECS}s unless firewall-confirm runs (backup $backup)"

  if [[ -s "$backup/host.fw" ]] && ! grep -qxF "$FW_MARKER" "$backup/host.fw"; then
    log INFO "replacing a disabled host.fw; its old content is kept in $backup/host.fw"
  fi

  tmp=$(mktemp)
  cat > "$tmp" <<FW
$FW_MARKER
[OPTIONS]
enable: 1

[ALIASES]
local_network $OPERATOR_WG_IP # operator workstation via wg-oob

[IPSET management]
$OPERATOR_WG_IP # operator workstation via wg-oob
FW
  fw_write "$cluster_fw" "$tmp"

  {
    printf '%s\n[OPTIONS]\nenable: 1\nnftables: 1\n\n[RULES]\n' "$FW_MARKER"
    printf 'IN ACCEPT -i %s -p udp -dport %s # wg-oob transport\n' "$wan" "$WG_OOB_PORT"
    printf 'IN ACCEPT -i %s -source %s -p tcp -dport 8006 # PVE API, operator only\n' "$WG_OOB_IF" "$OPERATOR_WG_IP"
    printf 'IN ACCEPT -i %s -source %s -p tcp -dport 22 # SSH, operator only\n' "$WG_OOB_IF" "$OPERATOR_WG_IP"
    if [[ "$FW_TAILSCALE_TEMP" == "1" ]]; then
      printf '# Temporary until the tailscaled-off card (INV-04):\n'
      printf 'IN ACCEPT -i tailscale0 # tailnet access\n'
      printf 'IN ACCEPT -i %s -p udp -dport 41641 # tailscale direct connections\n' "$wan"
    fi
  } > "$tmp"
  fw_write "$host_fw" "$tmp"

  # pveproxy: keep any other settings, replace the three this stage owns.
  {
    [[ -e "$proxy_cfg" ]] && grep -vE '^[[:space:]]*(LISTEN_IP|POLICY|ALLOW_FROM)=|^# (Managed by bootstrap-pve-host|LISTEN_IP unset)' "$proxy_cfg" || true
    printf '%s\n# LISTEN_IP unset: listen on all addresses; the host firewall limits who gets through.\n' "$FW_MARKER"
    printf 'POLICY="deny"\nALLOW_FROM="127.0.0.1,::1,%s"\n' "$OPERATOR_WG_IP"
  } > "$tmp"
  install -m 644 "$tmp" "$proxy_cfg"
  rm -f "$tmp"

  systemctl restart pveproxy
  pve-firewall restart
  systemctl restart proxmox-firewall

  # Actual state, not unit state.
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    nft list tables 2>/dev/null | grep -q 'proxmox-firewall' && break
    sleep 1
  done
  nft list tables 2>/dev/null | grep -q 'proxmox-firewall' \
    || log WARN "no proxmox-firewall nftables table yet; the rollback will fire if checks fail"
  ss -Htln 'sport = :8006' | grep -Eq '(\*|0\.0\.0\.0|\[::\]):8006' \
    || log WARN "pveproxy is not listening on all addresses"
  [[ "$(wg show "$WG_OOB_IF" listen-port)" == "$WG_OOB_PORT" ]] || log WARN "$WG_OOB_IF stopped listening"

  log INFO "nftables tables: $(nft list tables 2>/dev/null | awk '{print $2"/"$3}' | tr '\n' ' ')"
  cat <<NEXT
[OK] firewall applied on $node (WAN interface $wan)

Now, from the workstation, within ${FW_ROLLBACK_SECS}s:
  lab/verify/wg-oob-check.sh $(site_name)
  and check the Tailscale path still answers. Then keep it with:
  lab/push-stage.sh $(site_name) firewall-confirm
If nothing confirms, the backup is restored automatically.
NEXT
}

stage_firewall_confirm() {
  require_root
  if systemctl is-active --quiet "$FW_ROLLBACK_UNIT.timer"; then
    systemctl stop "$FW_ROLLBACK_UNIT.timer"
    systemctl reset-failed "$FW_ROLLBACK_UNIT.timer" "$FW_ROLLBACK_UNIT.service" >/dev/null 2>&1 || true
    log OK "rollback cancelled; the firewall stays"
  elif [[ -s "$FW_STATE_DIR/last-rollback" ]]; then
    die "no rollback pending: the last apply was already rolled back ($(cat "$FW_STATE_DIR/last-rollback"))"
  else
    die "no rollback pending"
  fi
}

stage_status() {
  require_root
  if ip link show "$WG_OOB_IF" >/dev/null 2>&1; then
    wg show "$WG_OOB_IF"
  else
    log INFO "$WG_OOB_IF is not up"
  fi
  printf 'wg-quick@%s: %s, %s\n' "$WG_OOB_IF" \
    "$(systemctl is-enabled "wg-quick@$WG_OOB_IF" 2>/dev/null || true)" \
    "$(systemctl is-active "wg-quick@$WG_OOB_IF" 2>/dev/null || true)"
  if systemctl is-active --quiet "$FW_ROLLBACK_UNIT.timer"; then
    log WARN "firewall rollback pending: $(systemctl list-timers "$FW_ROLLBACK_UNIT.timer" --no-legend | awk '{print $1, $2, $3, "("$4, $5")"}')"
  fi
  firewall_note
}

case "${1:-}" in
  wg-oob) stage_wg_oob ;;
  firewall) stage_firewall ;;
  firewall-confirm) stage_firewall_confirm ;;
  status) stage_status ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
