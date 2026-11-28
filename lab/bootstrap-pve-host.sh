#!/usr/bin/env bash
# bootstrap-pve-host.sh: host-admin bootstrap for a Proxmox VE 9.x host (RFC-001 Rev 1.2.1).
#
# Runs as root on the PVE host. Normally started from the workstation with
# lab/push-stage.sh, which passes the settings below as environment variables.
# Every stage is idempotent and can be re-run.
#
#   bootstrap-pve-host.sh wg-oob   Plane 1 tunnel: wg-oob on udp/$WG_OOB_PORT
#   bootstrap-pve-host.sh status   Show what the stages have set up
#
# Settings (environment):
#   WG_OOB_ADDR          10.90.253.1/24 (site A) or 10.90.253.2/24 (site B)   required for wg-oob
#   OPERATOR_WG_PUBKEY   the workstation's wg-oob public key                  required for wg-oob
#   OPERATOR_WG_IP       default 10.90.253.10
#   WG_OOB_PORT          default 51821 (ASM-02); push-stage.sh passes SITE_*_WG_OOB_PORT
#
# This stage does not touch Tailscale or the Proxmox firewall; both have their own cards.
# Rollback: systemctl disable --now wg-quick@wg-oob
set -euo pipefail

WG_OOB_IF="wg-oob"
WG_OOB_PORT="${WG_OOB_PORT:-51821}"
WG_OOB_ADDR="${WG_OOB_ADDR:-}"
OPERATOR_WG_PUBKEY="${OPERATOR_WG_PUBKEY:-}"
OPERATOR_WG_IP="${OPERATOR_WG_IP:-10.90.253.10}"
WG_DIR="/etc/wireguard"
KEY_FILE="$WG_DIR/$WG_OOB_IF.key"
CONF_FILE="$WG_DIR/$WG_OOB_IF.conf"

log() { printf '[%s] %s\n' "$1" "$2"; }
die() { log FAIL "$1" >&2; exit 1; }

usage() {
  cat <<'EOF'
usage: bootstrap-pve-host.sh <stage>

  wg-oob   Plane 1 tunnel: wg-oob on udp/WG_OOB_PORT, default 51821 (needs WG_OOB_ADDR, OPERATOR_WG_PUBKEY)
  status   Show what the stages have set up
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
  firewall_note
}

case "${1:-}" in
  wg-oob) stage_wg_oob ;;
  status) stage_status ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
