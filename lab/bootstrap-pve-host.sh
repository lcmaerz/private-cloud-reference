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
#   bootstrap-pve-host.sh tokens            Token policy, pools, roles, users, tokens, ACLs (INV-02)
#   bootstrap-pve-host.sh sdn               Guest trunk vmbr90, VLAN zone, tenant VNets, VNet ACLs
#   bootstrap-pve-host.sh template          AlmaLinux 10 GenericCloud template (ASM-01), signed + verified
#   bootstrap-pve-host.sh startup           Boot order of kit VMs from their tier-<name> tags (F-23)
#   bootstrap-pve-host.sh rotate-tokens     Regenerate kit token secrets in place (token-rotation)
#   bootstrap-pve-host.sh host-plane        Site B host plane: vmbr91, cache, msp_oob, pbs-b, audit-sink-b (E-01)
#   bootstrap-pve-host.sh audit-upload      Host journals to audit-sink-b (both sites)
#   bootstrap-pve-host.sh pbs-tenants       pbs-b tenant namespaces, tokens, retention (Site B)
#   bootstrap-pve-host.sh pbs-storage       per-tenant PBS storages + jobs (secrets on stdin)
#   bootstrap-pve-host.sh host-metrics      wg-metrics to the site's edge gateway, node exporter + PVE status
#                                           (Site B also pbs-b and audit-sink-b; card hostplane-metrics)
#   bootstrap-pve-host.sh pbs-rotate        Site B: regenerate pbs-b token secrets due for rotation
#   bootstrap-pve-host.sh pbs-operator      Site B: operator@pbs UI login (Admin); password via pbs-operator.sh
#   bootstrap-pve-host.sh status   Show what the stages have set up
#
# Settings (environment):
#   WG_OOB_ADDR          10.90.253.1/24 (site A) or 10.90.253.2/24 (site B)   required for wg-oob
#   OPERATOR_WG_PUBKEY   the workstation's wg-oob public key                  required for wg-oob
#   OPERATOR_WG_IP       default 10.90.253.10
#   SITE_PEER_PUBKEY, SITE_PEER_ENDPOINT, SITE_PEER_ALLOWED
#                        wg-oob: the other site's host as a peer (E-01); push-stage.sh sets them
#   WG_OOB_PORT          default 51821 (ASM-02); push-stage.sh passes SITE_*_WG_OOB_PORT
#   WAN_IF               firewall: WAN-facing interface, default: the default route's device
#   FW_ROLLBACK_SECS     firewall: seconds until the automatic rollback, default 600
#   FW_TAILSCALE_TEMP    firewall: 1 (default) keeps tailscale0 and udp/41641 open until
#                        the tailscaled-off card; 0 drops them, which also makes any
#                        tailscale serve domain on the host unreachable
#   VM_STORAGE           tokens: storage for kit VM disks (SITE_*_VM_STORAGE)    required for tokens
#   PROBE_VMID           tokens: probe VM id, default 8150 (site A) / 8250 (site B)
#   TOKEN_DAYS           tokens, rotate-tokens: lifetime of new secrets, default 89 (policy max 90)
#   ROTATE_WITHIN_DAYS   rotate-tokens: rotate tokens with at most this many days left (default 14)
#   ROTATE_FORCE         rotate-tokens: 1 rotates every kit token regardless of expiry
#   TEMPLATE_VMID        template: default 8190 (site A) / 8290 (site B)
#   TEMPLATE_IMAGE       template: pin a dated GenericCloud file name; default: newest dated build
#   EDGE_WG_PUBKEY, EDGE_WG_ENDPOINT
#                        host-metrics: the site's edge gateway (wg0 public key, ip:port); push-stage.sh sets them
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
# Site B host plane (E-01): vmbr91, routed to wg-oob only by msp_oob.
HP_BRIDGE="vmbr91"
HP_NET="10.90.252.0/24"
HP_HOST_IP="10.90.252.1"
# Host metrics (card hostplane-metrics): each host is a wg0 peer of its own site's edge gateway
# (peer class 10.90.254.2x) and exposes node_exporter there to its site's collector only.
HM_IF="wg-metrics"
HM_PORT=9100
EDGE_WG_PUBKEY="${EDGE_WG_PUBKEY:-}"
EDGE_WG_ENDPOINT="${EDGE_WG_ENDPOINT:-}"
hm_addr() { case "$(site_name)" in site-a) echo 10.90.254.21 ;; site-b) echo 10.90.254.22 ;; esac; }
hm_collector() { case "$(site_name)" in site-a) echo 10.90.101.10 ;; site-b) echo 10.90.201.10 ;; esac; }
# wg-oob host-to-host peer (E-01), filled in by push-stage.sh from the other host.
SITE_PEER_PUBKEY="${SITE_PEER_PUBKEY:-}"
SITE_PEER_ENDPOINT="${SITE_PEER_ENDPOINT:-}"
SITE_PEER_ALLOWED="${SITE_PEER_ALLOWED:-}"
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
  tokens             Token policy, pools, roles, users, privsep tokens, ACLs (needs VM_STORAGE)
  sdn                vmbr90 guest trunk, VLAN zone cloudref, tenant VNets and their ACLs
  template           AlmaLinux 10 template from a signed, checksummed image (needs VM_STORAGE)
  startup            Startup order/up/down of kit VMs from their tier-<name> tags
  host-plane         Site B only: vmbr91, apt-cacher-ng, chrony, msp_oob, pbs-b, audit-sink-b (needs VM_STORAGE)
  audit-upload       Host journals -> audit-sink-b (systemd-journal-upload), both sites
  pbs-tenants        Site B only: pbs-b namespaces, per-host users, per-tenant tokens, retention jobs
  pbs-storage        Per-tenant PBS storages + daily jobs; token secrets on stdin (pbs-keys.sh)
  host-metrics       wg-metrics peer of the edge gateway, node exporter + PVE status (needs EDGE_WG_PUBKEY, EDGE_WG_ENDPOINT)
  pbs-rotate         Site B: regenerate pbs-b token secrets expiring within ROTATE_WITHIN_DAYS (ROTATE_FORCE=1: all)
  pbs-operator       Site B: operator@pbs UI login (Admin), password via pbs-operator.sh (PBS_OPERATOR_RESET=1: new one)
  rotate-tokens      New secret + expiry for kit tokens expiring within ROTATE_WITHIN_DAYS (14), ROTATE_FORCE=1: all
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
  if [[ -n "$SITE_PEER_PUBKEY" ]]; then
    # E-01: the other site's host, only for the Site B host plane (site A: pbs-b and
    # audit-sink-b; site B: pve-site-a). msp_oob on Site B allows exactly those flows.
    valid_key "$SITE_PEER_PUBKEY" || die "SITE_PEER_PUBKEY is not a WireGuard public key"
    [[ "$SITE_PEER_ENDPOINT" =~ ^[0-9.]+:[0-9]+$ ]] || die "SITE_PEER_ENDPOINT must be ip:port"
    [[ "$SITE_PEER_ALLOWED" =~ ^[0-9./,]+$ ]] || die "SITE_PEER_ALLOWED must be a list of CIDRs"
    cat >> "$tmp" <<EOF

[Peer]
# other site's host (E-01: Site B host plane only)
PublicKey = $SITE_PEER_PUBKEY
Endpoint = $SITE_PEER_ENDPOINT
AllowedIPs = $SITE_PEER_ALLOWED
PersistentKeepalive = 25
EOF
  fi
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
# PVE's own firewall owns everything addressed to the host. proxmox-firewall's built-in
# rule (tcp 22, 3128, 5900-5999, 8006 -> accept-management) accepts the management IPSet on
# *any* interface; with the operator address in it, a spoofed 10.90.253.10 SYN on vmbr0 was
# answered (Test 3, rp_filter=2). So local_network and the management IPSet are loopback
# only: the built-in matches nothing that arrives from outside, and host.fw accepts only the
# wg-oob port from the WAN side plus :8006/:22 from the operator, bound to wg-oob. pveproxy listens on all addresses (so localhost consumers keep working) and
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
local_network 127.0.0.1 # see stage comment: the built-in management allows must match nothing

[IPSET management]
127.0.0.1 # see stage comment
FW
  fw_write "$cluster_fw" "$tmp"

  {
    printf '%s\n[OPTIONS]\nenable: 1\nnftables: 1\n\n[RULES]\n' "$FW_MARKER"
    printf 'IN ACCEPT -i %s -p udp -dport %s # wg-oob transport\n' "$wan" "$WG_OOB_PORT"
    printf 'IN ACCEPT -i %s -source %s -p tcp -dport 8006 # PVE API, operator only\n' "$WG_OOB_IF" "$OPERATOR_WG_IP"
    printf 'IN ACCEPT -i %s -source %s -p tcp -dport 22 # SSH, operator only\n' "$WG_OOB_IF" "$OPERATOR_WG_IP"
    printf 'IN ACCEPT -i %s -source %s -p tcp -dport %s # node exporter, site collector only (hostplane-metrics)\n' "$HM_IF" "$(hm_collector)" "$HM_PORT"
    if [[ "$(site_name)" == site-b ]]; then
      # Site B host plane (E-01): host-plane VMs update through apt-cacher-ng and take time
      # from the host; nothing else of theirs reaches the host.
      printf 'IN ACCEPT -i %s -source %s -p tcp -dport 3142 # apt-cacher-ng for host-plane VMs\n' "$HP_BRIDGE" "$HP_NET"
      printf 'IN ACCEPT -i %s -source %s -p udp -dport 123 # NTP for host-plane VMs\n' "$HP_BRIDGE" "$HP_NET"
    fi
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
  for _ in 1 2 3 4 5 6 7 8 9 10; do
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

# --- tokens: token policy, pools, roles, users, tokens, ACLs (INV-02) ------------------
# Guest provisioning only: privsep tokens with an expiry, HTTPS API only, no Sys.* and no
# host SSH. One pool per token keeps the blast radius apart (INV-02):
#   cloud-ref            tenant A VMs      (tofu-tenant)
#   cloud-ref-tenant-b   tenant B VMs      (tofu-tenant-b, Site A only: tenant B has no DR site)
#   cloud-ref-platform   platform VMs      (tofu-platform)
#   cloud-ref-templates  clone sources     (all: clone + audit only)
# A tenant token reaches its own tenant's VMs and VNet only.
# VNet ACLs are granted by the sdn stage once the VNets exist.
# Secrets are written only to /root/cloud-ref/tokens/ (0600) for
# lab/workstation/fetch-tokens.sh, never printed.

TOKEN_ID="cloud-ref"
TOKEN_DAYS="${TOKEN_DAYS:-89}"
TOKEN_MAX_DAYS=90
VM_STORAGE="${VM_STORAGE:-}"
PROBE_VMID="${PROBE_VMID:-}"
TOKEN_DIR="/root/cloud-ref/tokens"

ensure_role() { # role privs
  if pveum role list --output-format json | python3 -c 'import json,sys; sys.exit(0 if any(r["roleid"]==sys.argv[1] for r in json.load(sys.stdin)) else 1)' "$1"; then
    pveum role modify "$1" --privs "$2"
  else
    pveum role add "$1" --privs "$2"
    log OK "role $1"
  fi
}
ensure_pool() { # pool comment
  pveum pool list --output-format json | python3 -c 'import json,sys; sys.exit(0 if any(p["poolid"]==sys.argv[1] for p in json.load(sys.stdin)) else 1)' "$1" \
    || { pveum pool add "$1" --comment "$2"; log OK "pool $1"; }
}
ensure_user() { # userid comment
  pveum user list --output-format json | python3 -c 'import json,sys; sys.exit(0 if any(u["userid"]==sys.argv[1] for u in json.load(sys.stdin)) else 1)' "$1" \
    || { pveum user add "$1" --comment "$2"; log OK "user $1 (no password: API tokens only)"; }
}
grant() { # path role userid: user and its privsep token both need the ACL (intersection)
  pveum acl modify "$1" --users "$3" --roles "$2" --propagate 1
  pveum acl modify "$1" --tokens "$3!$TOKEN_ID" --roles "$2" --propagate 1
}
token_state() { # userid -> "missing" | "<expire epoch> <privsep>"
  pveum user token list "$1" --output-format json 2>/dev/null | python3 -c '
import json, sys
for t in json.load(sys.stdin):
    if t["tokenid"] == sys.argv[1]:
        print(t.get("expire", 0), t.get("privsep", 0)); break
else:
    print("missing")' "$TOKEN_ID"
}
# Per site: tenant B exists on Site A only.
case "$(site_name)" in
  site-a) KIT_TOKEN_USERS="tofu-tenant@pve tofu-tenant-b@pve tofu-platform@pve tofu-probe@pve" ;;
  *) KIT_TOKEN_USERS="tofu-tenant@pve tofu-platform@pve tofu-probe@pve" ;;
esac
# pveum's JSON (add or modify --regenerate) on stdin -> the secret in a 0600 file for
# fetch-tokens.sh: never in argv, never printed.
store_secret() { # userid
  install -d -m 700 "$TOKEN_DIR"
  python3 -c '
import json, os, sys
d = json.load(sys.stdin)
v = d.get("value")
if not v: sys.exit("no token value in the pveum output")
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    f.write(v + "\n")' "$TOKEN_DIR/$1!$TOKEN_ID.secret"
}
ensure_token() { # userid comment
  local state expire
  state=$(token_state "$1")
  if [[ "$state" != "missing" ]]; then
    expire=${state% *}
    if (( expire > 0 && expire < $(date +%s) )); then
      log WARN "$1!$TOKEN_ID expired $(date -d "@$expire" +%F): run the rotate-tokens stage"
    else
      log INFO "$1!$TOKEN_ID exists (expires $(date -d "@$expire" +%F)); secret not regenerated"
    fi
    return 0
  fi
  expire=$(( $(date +%s) + TOKEN_DAYS * 86400 ))
  pveum user token add "$1" "$TOKEN_ID" --privsep 1 --expire "$expire" --comment "$2" --output-format json \
    | store_secret "$1"
  log OK "token $1!$TOKEN_ID (privsep, expires $(date -d "@$expire" +%F)); secret waiting for fetch-tokens.sh"
}

# Expiry watch (token-rotation card): a daily timer logs to the journal (auth facility, so it
# travels with the host audit stream to audit-sink-b once that exists) when a kit token has
# TOKEN_WARN_DAYS or less left (warning) or has expired (crit).
TOKEN_WARN_DAYS=14
EXPIRY_BIN=/usr/local/sbin/cloud-ref-token-expiry
ensure_expiry_watch() {
  local tmp changed=0
  tmp=$(mktemp)
  cat > "$tmp" <<WATCH
#!/bin/bash
# cloud-ref token expiry watch (managed by bootstrap-pve-host.sh tokens stage).
# WARN_DAYS overrides the threshold; DRILL=1 marks the log lines as a drill.
set -u
warn=\${WARN_DAYS:-$TOKEN_WARN_DAYS}; tag=\${DRILL:+"[drill] "}; now=\$(date +%s)
for u in $KIT_TOKEN_USERS; do
  exp=\$(pveum user token list "\$u" --output-format json 2>/dev/null | python3 -c '
import json, sys
print(next((t.get("expire", 0) for t in json.load(sys.stdin) if t["tokenid"] == "$TOKEN_ID"), -1))')
  if [ "\$exp" -lt 0 ]; then echo "token=\$u!$TOKEN_ID state=missing"; continue; fi
  days=\$(( (exp - now) / 86400 ))
  if [ "\$exp" -le "\$now" ]; then state=expired; prio=auth.crit
  elif [ "\$days" -le "\$warn" ]; then state=expiring; prio=auth.warning
  else state=ok; prio=""; fi
  echo "token=\$u!$TOKEN_ID days=\$days state=\$state"
  [ -n "\$prio" ] && logger -t cloud-ref-token-expiry -p "\$prio" \
    "\${tag}\$u!$TOKEN_ID \$state (\$days days left, expires \$(date -d "@\$exp" +%F)): run the rotate-tokens stage"
done
exit 0
WATCH
  if ! cmp -s "$tmp" "$EXPIRY_BIN" 2>/dev/null; then install -m 0755 "$tmp" "$EXPIRY_BIN"; changed=1; fi
  cat > "$tmp" <<UNIT
[Unit]
Description=cloud-ref: warn about kit API tokens that expire within $TOKEN_WARN_DAYS days
[Service]
Type=oneshot
ExecStart=$EXPIRY_BIN
UNIT
  if ! cmp -s "$tmp" /etc/systemd/system/cloud-ref-token-expiry.service 2>/dev/null; then
    install -m 0644 "$tmp" /etc/systemd/system/cloud-ref-token-expiry.service; changed=1
  fi
  cat > "$tmp" <<UNIT
[Unit]
Description=cloud-ref: daily token expiry watch
[Timer]
OnCalendar=*-*-* 06:00:00
Persistent=true
[Install]
WantedBy=timers.target
UNIT
  if ! cmp -s "$tmp" /etc/systemd/system/cloud-ref-token-expiry.timer 2>/dev/null; then
    install -m 0644 "$tmp" /etc/systemd/system/cloud-ref-token-expiry.timer; changed=1
  fi
  rm -f "$tmp"
  (( changed )) && systemctl daemon-reload
  systemctl enable --now cloud-ref-token-expiry.timer >/dev/null 2>&1
  systemctl is-active --quiet cloud-ref-token-expiry.timer || die "cloud-ref-token-expiry.timer is not active"
  (( changed )) && log OK "token expiry watch: daily, warns at $TOKEN_WARN_DAYS days ($EXPIRY_BIN)"
  return 0
}

stage_tokens() {
  require_root
  require_pve
  local site range_lo range_hi
  site=$(site_name)
  case "$site" in
    site-a) range_lo=8100; range_hi=8199; PROBE_VMID=${PROBE_VMID:-8150} ;;
    site-b) range_lo=8200; range_hi=8299; PROBE_VMID=${PROBE_VMID:-8250} ;;
    *) die "WG_OOB_ADDR must identify the site (10.90.253.1 or .2)" ;;
  esac
  [[ -n "$VM_STORAGE" ]] || die "VM_STORAGE is required (SITE_*_VM_STORAGE in .env)"
  pvesm status --storage "$VM_STORAGE" >/dev/null 2>&1 || die "storage '$VM_STORAGE' does not exist or is inactive"
  pvesh get "/storage/$VM_STORAGE" --output-format json | python3 -c 'import json,sys; sys.exit(0 if "images" in json.load(sys.stdin).get("content","") else 1)' \
    || die "storage '$VM_STORAGE' does not allow VM disks (content 'images')"
  [[ "$PROBE_VMID" =~ ^[0-9]+$ ]] && (( PROBE_VMID >= range_lo && PROBE_VMID <= range_hi )) \
    || die "PROBE_VMID must be in $range_lo-$range_hi for $site (got '$PROBE_VMID')"
  [[ "$TOKEN_DAYS" =~ ^[0-9]+$ ]] && (( TOKEN_DAYS >= 1 && TOKEN_DAYS <= TOKEN_MAX_DAYS )) \
    || die "TOKEN_DAYS must be 1-$TOKEN_MAX_DAYS (got '$TOKEN_DAYS')"

  # Datacenter token policy first, so the kit's own tokens are created under it.
  pvesh set /cluster/options --token-policy \
    "require-expiry=1,max-lifetime=$(( TOKEN_MAX_DAYS * 86400 )),require-privilege-separation=1"

  ensure_pool cloud-ref "cloud-ref: tenant A VMs (tofu-tenant)"
  [[ "$site" == site-a ]] && ensure_pool cloud-ref-tenant-b "cloud-ref: tenant B VMs (tofu-tenant-b)"
  ensure_pool cloud-ref-platform "cloud-ref: edge gateways and probe (tofu-platform)"
  ensure_pool cloud-ref-templates "cloud-ref: clone sources"

  local vm_privs="Pool.Allocate,Pool.Audit,VM.Allocate,VM.Audit,VM.Clone,VM.Config.CDROM,VM.Config.CPU,VM.Config.Cloudinit,VM.Config.Disk,VM.Config.HWType,VM.Config.Memory,VM.Config.Network,VM.Config.Options,VM.PowerMgmt,VM.GuestAgent.Audit"
  ensure_role CloudRefVM "$vm_privs"
  ensure_role CloudRefStorage "Datastore.AllocateSpace,Datastore.Audit"
  ensure_role CloudRefNet "SDN.Use"
  ensure_role CloudRefClone "VM.Clone,VM.Audit"
  ensure_role CloudRefProbe "VM.PowerMgmt,VM.Audit"

  ensure_user tofu-tenant@pve "cloud-ref: OpenTofu, tenant A VMs"
  [[ "$site" == site-a ]] && ensure_user tofu-tenant-b@pve "cloud-ref: OpenTofu, tenant B VMs"
  ensure_user tofu-platform@pve "cloud-ref: OpenTofu, edge gateways and probe"
  ensure_user tofu-probe@pve "cloud-ref: drill power control for the probe VM"

  # Tokens before ACLs: --tokens needs the token to exist.
  ensure_token tofu-tenant@pve "cloud-ref tenant A provisioning"
  [[ "$site" == site-a ]] && ensure_token tofu-tenant-b@pve "cloud-ref tenant B provisioning"
  ensure_token tofu-platform@pve "cloud-ref platform provisioning"
  ensure_token tofu-probe@pve "cloud-ref probe power control"

  grant /pool/cloud-ref CloudRefVM tofu-tenant@pve
  grant /pool/cloud-ref-templates CloudRefClone tofu-tenant@pve
  grant "/storage/$VM_STORAGE" CloudRefStorage tofu-tenant@pve

  if [[ "$site" == site-a ]]; then
    grant /pool/cloud-ref-tenant-b CloudRefVM tofu-tenant-b@pve
    grant /pool/cloud-ref-templates CloudRefClone tofu-tenant-b@pve
    grant "/storage/$VM_STORAGE" CloudRefStorage tofu-tenant-b@pve
  fi

  grant /pool/cloud-ref-platform CloudRefVM tofu-platform@pve
  grant /pool/cloud-ref-templates CloudRefClone tofu-platform@pve
  grant "/storage/$VM_STORAGE" CloudRefStorage tofu-platform@pve
  grant /sdn/zones/localnetwork/vmbr0 CloudRefNet tofu-platform@pve

  grant "/vms/$PROBE_VMID" CloudRefProbe tofu-probe@pve

  # Actual state: policy, token flags, and no Sys.* in any token's effective permissions.
  grep -q '^token-policy:.*require-expiry=1' /etc/pve/datacenter.cfg || die "token policy not in datacenter.cfg"
  local u state
  for u in $KIT_TOKEN_USERS; do
    state=$(token_state "$u")
    [[ "$state" != "missing" && "${state#* }" == "1" && "${state% *}" -gt 0 ]] \
      || die "$u!$TOKEN_ID is not a privsep token with an expiry ($state)"
    if pveum user token permissions "$u" "$TOKEN_ID" --output-format json | grep -q '"Sys\.'; then
      die "$u!$TOKEN_ID has a Sys.* privilege"
    fi
  done

  ensure_expiry_watch
  "$EXPIRY_BIN" | sed 's/^/     /'

  local pending
  pending=$(find "$TOKEN_DIR" -maxdepth 1 -type f -name '*.secret' 2>/dev/null | wc -l)
  cat <<NEXT
[OK] tokens stage done on $(hostname -s) ($site): policy, pools, 5 roles, users and tokens $KIT_TOKEN_USERS, ACLs
     VM storage $VM_STORAGE, probe VMID $PROBE_VMID. VNet ACLs come with the sdn stage.

$pending secret(s) waiting on the host. From the workstation:
  lab/workstation/fetch-tokens.sh $site     (stores them in the login Keychain, deletes the host copy)
  lab/verify/tokens-check.sh $site
NEXT
}

# --- host-plane: Site B host plane (E-01, S-01) ------------------------------------------
# Site B only. vmbr91 (10.90.252.0/24, no physical port, IPv6 off) carries the two host-plane
# VMs; the host is 10.90.252.1 and their only way out:
#   - apt-cacher-ng on 10.90.252.1:3142 from its own config dir, ForceManaged: Debian and
#     Proxmox repos only
#   - chrony on the host serves 10.90.252.0/24
#   - msp_oob routes exactly pve-site-a -> pbs-b:8007 / audit-sink-b:19532 and operator ->
#     pbs-b:8007 between wg-oob and vmbr91, logs and drops the rest; vmbr0 never forwards
# The VMs are made here as root (INV-02: no OpenTofu token may attach vmbr91), Debian 13
# genericcloud (no OpenPGP signature exists for it: SHA512SUMS from cloud.debian.org itself
# over HTTPS, F-26), each with its guest firewall written before first boot (E-02), and
# configured over SSH from the host with a key generated here. Host-plane VMs are Debian
# (pbs-b, audit-sink-b): they update through the cache, which serves only Debian/Proxmox.
#   pbs-b         8220  10.90.252.20  PBS (no-subscription repo), datastore `cloud-ref` on its own disk
#   audit-sink-b  8221  10.90.252.21  systemd-journal-remote on 19532: the off-host copy of
#                                     both hosts' journals (unsealed; the hosts seal, F-34)
HP_POOL="cloud-ref-hostplane"
HP_DIR="/root/cloud-ref/hostplane"
HP_KEY="$HP_DIR/id_ed25519"
HP_KNOWN="$HP_DIR/known_hosts"
HP_IF_MARKER="#cloud-ref: host plane (host-plane stage). No physical port, host-only."
HP_DATASTORE_GB="${HP_DATASTORE_GB:-200}"
DEB_CLOUD_BASE="https://cloud.debian.org/images/cloud/trixie"
ACNG_CONF="/etc/apt-cacher-ng/zz-cloud-ref.conf"   # earlier location, removed
ACNG_DIR="/etc/cloud-ref/apt-cacher-ng"
MSP_OOB_NFT="/etc/msp/msp_oob.nft"
MSP_OOB_UNIT="/etc/systemd/system/msp-oob.service"
FSS_DIR="/root/cloud-ref/fss"

hp_vms() { # "vmid:name:ip:mem_mb:cores:disk_gb:extra_disk_gb" lines
  printf '%s\n' "8220:pbs-b:10.90.252.20:4096:2:16:$HP_DATASTORE_GB" "8221:audit-sink-b:10.90.252.21:1024:2:16:0"
}

ensure_hp_bridge() {
  if grep -qx "auto $HP_BRIDGE" "$NET_IF_FILE"; then
    grep -qxF "$HP_IF_MARKER" "$NET_IF_FILE" || die "$HP_BRIDGE is already defined in $NET_IF_FILE but not by this stage"
    return 0
  fi
  [[ ! -e /etc/network/interfaces.new ]] || die "/etc/network/interfaces.new exists: apply or revert the pending network changes first"
  if ifquery -a -c 2>&1 | grep -qiE '\[ *fail *\]'; then
    die "running network config differs from $NET_IF_FILE (ifquery -a -c): a reload would apply more than $HP_BRIDGE"
  fi
  ip link show "$HP_BRIDGE" >/dev/null 2>&1 && die "$HP_BRIDGE exists at runtime but not in $NET_IF_FILE"
  local before after backup
  before=$(host_net_fingerprint)
  backup="$NET_IF_FILE.cloud-ref-$(date -u +%Y%m%dT%H%M%SZ)-hp"
  cp -p "$NET_IF_FILE" "$backup"
  cat >> "$NET_IF_FILE" <<IFACE

auto $HP_BRIDGE
iface $HP_BRIDGE inet static
	address $HP_HOST_IP/24
	bridge-ports none
	bridge-stp off
	bridge-fd 0
	post-up sysctl -q -w net.ipv6.conf.$HP_BRIDGE.disable_ipv6=1
$HP_IF_MARKER
IFACE
  if ! ifreload -a; then
    cp -p "$backup" "$NET_IF_FILE"; ifreload -a || true
    die "ifreload failed; restored $NET_IF_FILE from $backup"
  fi
  after=$(host_net_fingerprint)
  if [[ "$before" != "$after" ]]; then
    cp -p "$backup" "$NET_IF_FILE"; ifreload -a || true
    die "host addresses or default routes changed during the reload; restored $NET_IF_FILE from $backup"
  fi
  log OK "$HP_BRIDGE added ($HP_HOST_IP/24, backup $backup); other host addresses and routes unchanged"
}

ensure_pkg() { # packages...
  local missing="" p
  for p in "$@"; do dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing="$missing $p"; done
  [[ -z "$missing" ]] && return 0
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q $missing >/dev/null
  log OK "installed$missing"
}

ensure_acng() {
  ensure_pkg apt-cacher-ng
  # Own config directory: Debian's acng.conf remaps Ubuntu, Kali, Arch, Fedora and more, and
  # with ForceManaged every remapped repo is allowed; a later file cannot unmap them (F-31).
  # apt-cacher-ng runs with -c $ACNG_DIR, which holds only this file.
  local tmp changed=0
  install -d -m 0755 "$ACNG_DIR"
  tmp=$(mktemp)
  cat > "$tmp" <<ACNG
# Managed by bootstrap-pve-host.sh (stage host-plane). Host-plane VMs only ($HP_BRIDGE).
CacheDir: /var/cache/apt-cacher-ng
LogDir: /var/log/apt-cacher-ng
SupportDir: /usr/lib/apt-cacher-ng
ExThreshold: 4
BindAddress: $HP_HOST_IP
Port: 3142
# Only the repositories remapped below may be fetched; no CONNECT tunnels, no report page.
ForceManaged: 1
PassThroughPattern: ^cloud-ref-never-matches\$
Remap-debrep: http://deb.debian.org/debian ; http://deb.debian.org/debian
Remap-secdeb: http://security.debian.org/debian-security ; http://deb.debian.org/debian-security
Remap-pbsrep: http://download.proxmox.com/debian/pbs ; http://download.proxmox.com/debian/pbs
ACNG
  if ! cmp -s "$tmp" "$ACNG_DIR/acng.conf" 2>/dev/null; then install -m 0644 "$tmp" "$ACNG_DIR/acng.conf"; changed=1; fi
  rm -f "$ACNG_CONF"   # the earlier drop-in into Debian's directory
  cat > "$tmp" <<UNIT
# Managed by bootstrap-pve-host.sh (stage host-plane)
[Service]
ExecStart=
ExecStart=/usr/sbin/apt-cacher-ng -c "$ACNG_DIR" ForeGround=1
UNIT
  install -d -m 0755 /etc/systemd/system/apt-cacher-ng.service.d
  if ! cmp -s "$tmp" /etc/systemd/system/apt-cacher-ng.service.d/cloud-ref.conf 2>/dev/null; then
    install -m 0644 "$tmp" /etc/systemd/system/apt-cacher-ng.service.d/cloud-ref.conf
    systemctl daemon-reload; changed=1
  fi
  rm -f "$tmp"
  systemctl enable apt-cacher-ng >/dev/null 2>&1
  if (( changed )) || ! systemctl is-active --quiet apt-cacher-ng; then
    systemctl restart apt-cacher-ng
    log OK "apt-cacher-ng on $HP_HOST_IP:3142 from $ACNG_DIR, Debian and Proxmox repos only"
  fi
}

ensure_hp_chrony() {
  local f=/etc/chrony/conf.d/cloud-ref-hostplane.conf
  if [[ "$(cat "$f" 2>/dev/null)" != "allow $HP_NET" ]]; then
    printf 'allow %s\n' "$HP_NET" > "$f"
    systemctl restart chrony
    log OK "chrony serves $HP_NET"
  fi
}

ensure_msp_oob() {
  install -d -m 0755 /etc/msp
  local tmp; tmp=$(mktemp)
  cat > "$tmp" <<'NFT'
#!/usr/sbin/nft -f
# /etc/msp/msp_oob.nft (pve-site-b): loaded by msp-oob.service, NEVER by nftables.service
# (Debian's stock /etc/nftables.conf starts with `flush ruleset` and would wipe proxmox-firewall).
# Managed by bootstrap-pve-host.sh (stage host-plane); RFC-001 section 5.
table inet msp_oob {}
delete table inet msp_oob

table inet msp_oob {
    chain forward {
        type filter hook forward priority filter + 10; policy accept;
        # policy accept + scoping: if br_netfilter pushes bridged guest frames through this
        # hook, a blanket drop would cut every guest on the host.
        iifname != { "wg-oob", "vmbr91", "wg-metrics" } oifname != { "wg-oob", "vmbr91", "wg-metrics" } accept
        ct state established,related accept
        ct state invalid drop
        iifname "wg-oob" ip saddr 10.90.253.1  ip daddr 10.90.252.20 tcp dport 8007  accept
        iifname "wg-oob" ip saddr 10.90.253.1  ip daddr 10.90.252.21 tcp dport 19532 accept
        iifname "wg-oob" ip saddr 10.90.253.10 ip daddr 10.90.252.20 tcp dport 8007  accept
        # obs-core-b scrapes the host-plane VMs' node exporters through edge-gw-b's wg0 peer
        # link (hostplane-metrics); one port, counted.
        iifname "wg-metrics" ip saddr 10.90.201.10 ip daddr { 10.90.252.20, 10.90.252.21 } tcp dport 9100 counter accept
        counter log prefix "msp_oob drop: " drop
    }
}
NFT
  nft -c -f "$tmp" || die "msp_oob ruleset does not validate"
  local changed=0
  if ! cmp -s "$tmp" "$MSP_OOB_NFT" 2>/dev/null; then install -m 0644 "$tmp" "$MSP_OOB_NFT"; changed=1; fi
  cat > "$tmp" <<UNIT
# Managed by bootstrap-pve-host.sh (stage host-plane)
[Unit]
Description=Host-plane forward rules (msp_oob)
# Per-interface forwarding lives on the interface: a restart of wg-quick@wg-oob recreates
# wg-oob with forwarding=0 (F-28). PartOf + WantedBy make every wg-oob (re)start set it again.
After=network-online.target proxmox-firewall.service wg-quick@wg-oob.service wg-quick@wg-metrics.service
Wants=network-online.target
PartOf=wg-quick@wg-oob.service wg-quick@wg-metrics.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f $MSP_OOB_NFT
ExecStartPost=/usr/sbin/sysctl -w net.ipv4.conf.wg-oob.forwarding=1 net.ipv4.conf.$HP_BRIDGE.forwarding=1
# wg-metrics (hostplane-metrics) exists only after that stage: '-' tolerates its absence.
ExecStartPost=-/usr/sbin/sysctl -w net.ipv4.conf.wg-metrics.forwarding=1
ExecReload=/usr/sbin/nft -f $MSP_OOB_NFT
ExecStop=/usr/sbin/sysctl -w net.ipv4.conf.wg-oob.forwarding=0 net.ipv4.conf.$HP_BRIDGE.forwarding=0
ExecStop=-/usr/sbin/sysctl -w net.ipv4.conf.wg-metrics.forwarding=0

[Install]
WantedBy=multi-user.target wg-quick@wg-oob.service wg-quick@wg-metrics.service
UNIT
  if ! cmp -s "$tmp" "$MSP_OOB_UNIT" 2>/dev/null; then install -m 0644 "$tmp" "$MSP_OOB_UNIT"; systemctl daemon-reload; changed=1; fi
  rm -f "$tmp"
  # reenable: the WantedBy list changed (install symlinks under wg-quick@wg-oob too).
  systemctl reenable msp-oob >/dev/null 2>&1
  if (( changed )) || ! systemctl is-active --quiet msp-oob; then
    systemctl restart msp-oob
    log OK "msp_oob loaded (wg-oob <-> $HP_BRIDGE)"
  fi
  # ifupdown2 forces forwarding=1 on vmbr91 (an addressed bridge) on every reload, even with
  # msp-oob stopped and its table gone (F-35). The hook ties it to msp-oob: 1 only while active.
  local hook=/etc/network/if-up.d/cloud-ref-hostplane
  tmp=$(mktemp)
  cat > "$tmp" <<HOOK
#!/bin/sh
# Managed by bootstrap-pve-host.sh (stage host-plane): $HP_BRIDGE forwards only while msp_oob is loaded.
[ "\$IFACE" = "$HP_BRIDGE" ] || exit 0
if systemctl is-active --quiet msp-oob && nft list table inet msp_oob >/dev/null 2>&1; then v=1; else v=0; fi
sysctl -q -w "net.ipv4.conf.$HP_BRIDGE.forwarding=\$v" >/dev/null 2>&1 || true
HOOK
  if ! cmp -s "$tmp" "$hook" 2>/dev/null; then install -m 0755 "$tmp" "$hook"; log OK "ifupdown2 hook $hook"; fi
  rm -f "$tmp"
  nft list table inet msp_oob >/dev/null 2>&1 || die "table inet msp_oob is not loaded"
  [[ "$(sysctl -n net.ipv4.conf.wg-oob.forwarding)$(sysctl -n "net.ipv4.conf.$HP_BRIDGE.forwarding")" == 11 ]] \
    || die "forwarding is not on for wg-oob/$HP_BRIDGE"
}

hp_image() { # -> path of the verified Debian 13 genericcloud image
  install -d -m 700 "$IMAGE_DIR"
  local d name sums want got
  d=$(curl -fsS --proto =https -m 30 "$DEB_CLOUD_BASE/" | grep -oE 'href="20[0-9]{6}-[0-9]+/"' | sed 's/href="//; s|/"||' | sort -V | tail -1)
  [[ -n "$d" ]] || die "no dated Debian 13 cloud build found at $DEB_CLOUD_BASE"
  name="debian-13-genericcloud-amd64-$d.qcow2"
  if [[ ! -s "$IMAGE_DIR/$name.sha512" ]]; then
    # The checksum from the origin itself, no redirect to a mirror (the image may come from one).
    sums=$(curl -fsS --proto =https --max-redirs 0 -m 30 "$DEB_CLOUD_BASE/$d/SHA512SUMS") || die "could not fetch SHA512SUMS from cloud.debian.org"
    want=$(printf '%s\n' "$sums" | awk -v n="$name" '$2 == n {print $1}')
    [[ "$want" =~ ^[0-9a-f]{128}$ ]] || die "no SHA512 for $name in SHA512SUMS"
    printf '%s  %s\n' "$want" "$name" > "$IMAGE_DIR/$name.sha512"
  fi
  want=$(cut -d' ' -f1 "$IMAGE_DIR/$name.sha512")
  if [[ ! -s "$IMAGE_DIR/$name" ]] || [[ "$(sha512sum "$IMAGE_DIR/$name" | cut -d' ' -f1)" != "$want" ]]; then
    log INFO "downloading $DEB_CLOUD_BASE/$d/$name" >&2
    curl -fSL --proto =https -m 1800 -o "$IMAGE_DIR/$name.part" "$DEB_CLOUD_BASE/$d/$name" >&2 || die "download failed"
    got=$(sha512sum "$IMAGE_DIR/$name.part" | cut -d' ' -f1)
    [[ "$got" == "$want" ]] || { rm -f "$IMAGE_DIR/$name.part"; die "SHA512 mismatch for $name"; }
    mv "$IMAGE_DIR/$name.part" "$IMAGE_DIR/$name"
    log OK "downloaded and verified $name (sha512 against cloud.debian.org's SHA512SUMS over HTTPS; F-26)" >&2
  fi
  printf '%s\n' "$IMAGE_DIR/$name"
}

hp_fw() { # vmid ip role -> <vmid>.fw (guest firewall, before first boot)
  local f="/etc/pve/firewall/$1.fw" tmp
  tmp=$(mktemp)
  {
    printf '# Managed by bootstrap-pve-host.sh (stage host-plane)\n[OPTIONS]\nenable: 1\nipfilter: 1\nmacfilter: 1\ndhcp: 0\nndp: 0\nradv: 0\npolicy_in: DROP\npolicy_out: DROP\n\n'
    printf '[IPSET ipfilter-net0]\n%s\n\n[RULES]\n' "$2"
    case "$3" in
      pbs-b)
        printf 'IN ACCEPT -source 10.90.253.1 -p tcp -dport 8007 # pve-site-a backups (E-01, via msp_oob)\n'
        printf 'IN ACCEPT -source %s -p tcp -dport 8007 # pve-site-b backups\n' "$HP_HOST_IP"
        printf 'IN ACCEPT -source %s -p tcp -dport 8007 # operator: PBS UI (via msp_oob)\n' "$OPERATOR_WG_IP" ;;
      audit-sink-b)
        printf 'IN ACCEPT -source 10.90.253.1 -p tcp -dport 19532 # pve-site-a journal upload (E-01, via msp_oob)\n'
        printf 'IN ACCEPT -source %s -p tcp -dport 19532 # pve-site-b journal upload\n' "$HP_HOST_IP" ;;
    esac
    printf 'IN ACCEPT -source %s -p tcp -dport 22 # host-admin SSH from pve-site-b only\n' "$HP_HOST_IP"
    printf 'IN ACCEPT -source 10.90.201.10 -p tcp -dport %s # node exporter for obs-core-b (hostplane-metrics, via msp_oob)\n' "$HM_PORT"
    printf 'OUT ACCEPT -dest %s -p tcp -dport 3142 # apt-cacher-ng\n' "$HP_HOST_IP"
    printf 'OUT ACCEPT -dest %s -p udp -dport 123 # NTP\n' "$HP_HOST_IP"
  } > "$tmp"
  if ! cmp -s "$tmp" "$f" 2>/dev/null; then cp "$tmp" "$f"; log OK "guest firewall $f"; fi
  rm -f "$tmp"
}

hp_ssh() { # ip -> run stdin as root on the VM
  ssh -i "$HP_KEY" -o BatchMode=yes -o ConnectTimeout=8 -o UserKnownHostsFile="$HP_KNOWN" \
    -o StrictHostKeyChecking=accept-new "ops@$1" "sudo -n bash -s"
}

ensure_hp_vm() { # vmid name ip mem cores disk extra image
  local vmid=$1 name=$2 ip=$3 mem=$4 cores=$5 disk=$6 extra=$7 img=$8
  if ! qm status "$vmid" >/dev/null 2>&1; then
    qm create "$vmid" --name "$name" --memory "$mem" --cores "$cores" --cpu x86-64-v3 --machine q35 \
      --scsihw virtio-scsi-single --net0 "virtio,bridge=$HP_BRIDGE,firewall=1" --serial0 socket \
      --vga serial0 --agent enabled=1 --ostype l26 --pool "$HP_POOL" --onboot 1 \
      --tags "cloud-ref;hostplane;tier-platform" \
      --description "cloud-ref host plane: $name ($ip). Debian 13 genericcloud $(basename "$img"). Managed by the host-plane stage, not OpenTofu (INV-02)."
    qm set "$vmid" --scsi0 "$VM_STORAGE:0,import-from=$img,discard=on,iothread=1" >/dev/null
    qm disk resize "$vmid" scsi0 "${disk}G" >/dev/null
    if (( extra > 0 )); then qm set "$vmid" --scsi1 "$VM_STORAGE:$extra,discard=on,iothread=1" >/dev/null; fi
    qm set "$vmid" --ide2 "$VM_STORAGE:cloudinit" --boot order=scsi0 --ipconfig0 "ip=$ip/24,gw=$HP_HOST_IP" \
      --ciuser ops --sshkeys "$HP_KEY.pub" --ciupgrade 0 --searchdomain msp.internal --nameserver 127.0.0.1 >/dev/null
    ssh-keygen -R "$ip" -f "$HP_KNOWN" >/dev/null 2>&1 || true
    log OK "VM $vmid $name created on $VM_STORAGE ($mem MB, $cores cores, ${disk}G$( (( extra > 0 )) && echo " + ${extra}G datastore"))"
  fi
  hp_fw "$vmid" "$ip" "$name"
  if [[ "$(qm status "$vmid" | awk '{print $2}')" != running ]]; then
    qm start "$vmid"
    log OK "VM $vmid $name started"
  fi
  for _ in $(seq 1 60); do
    echo true | hp_ssh "$ip" >/dev/null 2>&1 && return 0
    sleep 5
  done
  die "$name ($ip) not reachable over SSH from the host after 5 minutes"
}

hp_base_cfg() { # -> script: apt through the cache, NTP from the host
  cat <<'CFG'
set -eu
cloud-init status --wait >/dev/null 2>&1 || true
rm -f /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources
cat > /etc/apt/sources.list.d/debian.sources <<'SRC'
# Managed by bootstrap-pve-host.sh (stage host-plane): through apt-cacher-ng on the host.
Types: deb
URIs: http://deb.debian.org/debian
Suites: trixie trixie-updates
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: http://security.debian.org/debian-security
Suites: trixie-security
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
SRC
printf 'Acquire::http::Proxy "http://10.90.252.1:3142";\nAcquire::https::Proxy "DIRECT";\n' > /etc/apt/apt.conf.d/90cloud-ref-proxy
mkdir -p /etc/systemd/timesyncd.conf.d
printf '[Time]\nNTP=10.90.252.1\nFallbackNTP=\n' > /etc/systemd/timesyncd.conf.d/cloud-ref.conf
systemctl restart systemd-timesyncd 2>/dev/null || true
export DEBIAN_FRONTEND=noninteractive
apt-get update -q >/dev/null
apt-get -y -q -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold full-upgrade >/dev/null
echo base=ok
CFG
}

hp_pbs_cfg() { # proxmox keyring (base64) -> script
  cat <<CFG
set -eu
export DEBIAN_FRONTEND=noninteractive
echo '$1' | base64 -d > /usr/share/keyrings/proxmox-archive-keyring.gpg
cat > /etc/apt/sources.list.d/pbs.sources <<'SRC'
# Managed by bootstrap-pve-host.sh (stage host-plane)
Types: deb
URIs: http://download.proxmox.com/debian/pbs
Suites: trixie
Components: pbs-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
SRC
apt-get update -q >/dev/null
dpkg-query -W -f='\${Status}' proxmox-backup-server 2>/dev/null | grep -q 'install ok installed' \
  || apt-get install -y -q --no-install-recommends proxmox-backup-server >/dev/null
dev=/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1
[ -e "\$dev" ] || { echo "datastore disk missing"; exit 1; }
blkid "\$dev" >/dev/null 2>&1 || mkfs.ext4 -q -L pbs-cloudref "\$dev"
mkdir -p /mnt/datastore/cloud-ref-disk
grep -q 'LABEL=pbs-cloudref' /etc/fstab || echo 'LABEL=pbs-cloudref /mnt/datastore/cloud-ref-disk ext4 defaults,nofail 0 2' >> /etc/fstab
mountpoint -q /mnt/datastore/cloud-ref-disk || mount /mnt/datastore/cloud-ref-disk
proxmox-backup-manager datastore list --output-format json | grep -q '"name":"cloud-ref"' \
  || proxmox-backup-manager datastore create cloud-ref /mnt/datastore/cloud-ref-disk/store >/dev/null
echo pbs=\$(systemctl is-active proxmox-backup-proxy)
echo listen=\$(ss -Htln 'sport = :8007' | wc -l)
echo datastore=\$(proxmox-backup-manager datastore list --output-format json | grep -c '"name":"cloud-ref"')
CFG
}

hp_audit_cfg() {
  cat <<'CFG'
set -eu
export DEBIAN_FRONTEND=noninteractive
dpkg-query -W -f='${Status}' systemd-journal-remote 2>/dev/null | grep -q 'install ok installed' \
  || apt-get install -y -q systemd-journal-remote >/dev/null
mkdir -p /etc/systemd/journal-remote.conf.d /etc/systemd/system/systemd-journal-remote.service.d
# An off-host copy, not the seal: FSS on journal-remote cannot survive uploads that lag
# across a seal epoch (F-34), so each PVE host seals its own journal (audit-upload stage).
# MaxUse/KeepFree: the sink must never fill its disk (16G; F-29).
printf '[Remote]\nSeal=no\nSplitMode=host\nMaxUse=8G\nKeepFree=2G\n' > /etc/systemd/journal-remote.conf.d/cloud-ref.conf
# Plain HTTP: uploads arrive over wg-oob (WireGuard authenticates) or from the local host.
# StartLimitIntervalSec=0 + Restart: a burst of restarts must not leave the sink (and its
# socket) failed for good (F-33).
printf '[Unit]\nStartLimitIntervalSec=0\n[Service]\nRestart=on-failure\nRestartSec=5s\nExecStart=\nExecStart=/usr/lib/systemd/systemd-journal-remote --listen-http=-3 --output=/var/log/journal/remote/\n' \
  > /etc/systemd/system/systemd-journal-remote.service.d/cloud-ref.conf
# Leftovers of the sink-side sealing attempt (F-30, F-32): local journald seals normally again.
rm -f /etc/systemd/journald.conf.d/cloud-ref.conf /usr/local/sbin/cloud-ref-journal-remote-archive
mkdir -p /var/log/journal/remote
chown systemd-journal-remote:systemd-journal-remote /var/log/journal/remote
systemctl daemon-reload
systemctl restart systemd-journald
systemctl enable --now systemd-journal-remote.socket >/dev/null 2>&1
systemctl reset-failed systemd-journal-remote.service systemd-journal-remote.socket >/dev/null 2>&1 || true
systemctl restart systemd-journal-remote.socket
echo socket=$(systemctl is-active systemd-journal-remote.socket)
echo listen=$(ss -Htln 'sport = :19532' | wc -l)
CFG
}

stage_host_plane() {
  require_root
  require_pve
  [[ "$(site_name)" == site-b ]] || die "the host plane lives on Site B only (E-01)"
  [[ -n "$VM_STORAGE" ]] || die "VM_STORAGE is required (SITE_B_VM_STORAGE in .env)"
  [[ "$HP_DATASTORE_GB" =~ ^[0-9]+$ ]] || die "HP_DATASTORE_GB must be a number"
  grep -q -- "-i $HP_BRIDGE -source $HP_NET -p tcp -dport 3142" "/etc/pve/nodes/$(hostname -s)/host.fw" 2>/dev/null \
    || die "host.fw has no $HP_BRIDGE rules yet: run the firewall stage (and firewall-confirm) on site-b first"

  ensure_hp_bridge
  ensure_pkg nftables curl
  ensure_acng
  ensure_hp_chrony
  ensure_msp_oob
  ensure_pool "$HP_POOL" "cloud-ref: Site B host plane (no OpenTofu token has any ACL here)"

  install -d -m 700 "$HP_DIR" "$FSS_DIR"
  [[ -s "$HP_KEY" ]] || { ssh-keygen -q -t ed25519 -N '' -C "cloud-ref host-plane admin ($(hostname -s))" -f "$HP_KEY"; log OK "host-plane admin key $HP_KEY"; }

  local img line vmid name ip mem cores disk extra r key
  img=$(hp_image)
  while IFS=: read -r vmid name ip mem cores disk extra; do
    ensure_hp_vm "$vmid" "$name" "$ip" "$mem" "$cores" "$disk" "$extra" "$img"
    r=$(hp_base_cfg | hp_ssh "$ip") || die "$name: base config failed"
    [[ "$(printf '%s\n' "$r" | sed -n 's/^base=//p')" == ok ]] || die "$name: base config did not finish"
  done < <(hp_vms)

  r=$(hp_pbs_cfg "$(base64 -w0 /usr/share/keyrings/proxmox-archive-keyring.gpg)" | hp_ssh 10.90.252.20) || die "pbs-b: PBS config failed"
  [[ "$(printf '%s\n' "$r" | sed -n 's/^pbs=//p')/$(printf '%s\n' "$r" | sed -n 's/^listen=//p')/$(printf '%s\n' "$r" | sed -n 's/^datastore=//p')" == active/[1-9]*/1 ]] \
    || die "pbs-b: PBS not up as expected ($(printf '%s' "$r" | tr '\n' ' '))"
  log OK "pbs-b: proxmox-backup-proxy active on :8007, datastore cloud-ref"

  r=$(hp_audit_cfg | hp_ssh 10.90.252.21) || die "audit-sink-b: journal-remote config failed"
  [[ "$(printf '%s\n' "$r" | sed -n 's/^socket=//p')" == active ]] || die "audit-sink-b: journal-remote socket not active"
  log OK "audit-sink-b: systemd-journal-remote on :19532 (off-host copy; the hosts seal, F-34)"

  cat <<NEXT
[OK] host-plane stage done on $(hostname -s): $HP_BRIDGE $HP_HOST_IP/24, apt-cacher-ng, chrony, msp_oob,
     pbs-b 10.90.252.20 (datastore cloud-ref, ${HP_DATASTORE_GB}G), audit-sink-b 10.90.252.21 (journal-remote copy)
Next:
  lab/push-stage.sh site-b startup                 (boot order from tier-platform)
  lab/push-stage.sh site-a wg-oob; ... site-b wg-oob   (E-01 host peer)
  lab/push-stage.sh site-a audit-upload; ... site-b audit-upload   (host sealing + upload)
  lab/workstation/fetch-fss-key.sh site-a; ... site-b            (FSS verification keys)
  lab/verify/hostplane-check.sh
NEXT
}

# --- pbs-tenants / pbs-storage: per-tenant backups to pbs-b (card pbs-keys, S-01) -----------
# PBS side (pbs-tenants, on pve-site-b, applied to pbs-b over the host-plane admin key):
#   namespaces per tenant in datastore cloud-ref; one PBS user per PVE host (no password) and
#   one token per tenant, DatastoreBackup on that tenant's namespace only: a host can back up
#   and restore its tenants' VMs but cannot prune, delete or read another namespace (a
#   compromised host cannot wipe the backups). Retention runs server-side: prune per namespace
#   (keep-daily 7, weekly 4, monthly 3), GC daily, verify weekly. Token secrets go only to
#   /root/cloud-ref/pbs/<site>-<tenant>.secret (0600) on pve-site-b for pbs-keys.sh.
# PVE side (pbs-storage, on each host, secrets on stdin): one storage pbs-<tenant> per tenant,
#   pbs-b's certificate fingerprint pinned, client-side encryption key generated on the host
#   (/etc/pve/priv/storage/pbs-<tenant>.enc; pbs-keys.sh escrows it in the Keychain), and a
#   daily backup job for the tenant's VMs on this site (by tenant tag, RPO 24 h).
PBS_STORE="cloud-ref"
PBS_HOST="10.90.252.20"
PBS_SECRET_DIR="/root/cloud-ref/pbs"
PBS_BACKUP_TIME="${PBS_BACKUP_TIME:-02:30}"
PBS_FINGERPRINT="${PBS_FINGERPRINT:-}"

pbs_tenants() { # site -> tenant ids with a storage on that site's host
  case "$1" in
    site-a) printf '%s\n' tenant-a tenant-b ;;
    site-b) printf '%s\n' tenant-a tenant-b ;;   # DR of both tenants (V-08, dmz-ingress-site-b)
  esac
}

pbs_tenants_cfg() { # -> script for pbs-b
  cat <<CFG
set -eu
st=$PBS_STORE
have_ns() { proxmox-backup-debug api get /admin/datastore/\$st/namespace --output-format json | python3 -c 'import json,sys; sys.exit(0 if any(n.get("ns") == sys.argv[1] for n in json.load(sys.stdin)) else 1)' "\$1"; }
for t in tenant-a tenant-b; do
  have_ns "\$t" || { proxmox-backup-debug api create /admin/datastore/\$st/namespace --name "\$t" >/dev/null; echo "made ns \$t"; }
done
for pair in site-a:tenant-a site-a:tenant-b site-b:tenant-a site-b:tenant-b; do
  site=\${pair%:*}; t=\${pair#*:}; u="cloudref-\$site@pbs"
  # Users and tokens through the API: proxmox-backup-manager's text output panics on
  # generate-token and the subcommand takes no --output-format (PBS 4.2, F-36).
  proxmox-backup-manager user list --output-format json | grep -q "\"userid\":\"\$u\"" \
    || { proxmox-backup-debug api create /access/users --userid "\$u" --comment "cloud-ref backups from pve-\$site, tokens only" >/dev/null; echo "made user \$u"; }
  # Tokens can never exceed their user, so the user gets the same role on each of its namespaces.
  proxmox-backup-manager acl update "/datastore/\$st/\$t" DatastoreBackup --auth-id "\$u" >/dev/null
  # Tokens expire like the PVE ones (TOKEN_DAYS, max 90; card pbs-token-rotation): new ones at
  # creation, older ones without an expiry get one here; pbs-rotate renews them.
  exp=\$(( \$(date +%s) + $TOKEN_DAYS * 86400 ))
  if ! proxmox-backup-manager user list-tokens "\$u" --output-format json | grep -q "\"tokenid\":\"\$u!\$t\""; then
    v=\$(proxmox-backup-debug api create "/access/users/\$u/token/\$t" --comment "cloud-ref \$t" --expire "\$exp" --output-format json | python3 -c 'import json,sys; print(json.load(sys.stdin)["value"])')
    echo "secret \$site \$t \$v"; v=
  elif [ "\$(proxmox-backup-manager user list-tokens "\$u" --output-format json | python3 -c 'import json,sys; print(next((t.get("expire", 0) for t in json.load(sys.stdin) if t["tokenid"] == sys.argv[1]), 0))' "\$u!\$t")" = 0 ]; then
    proxmox-backup-debug api set "/access/users/\$u/token/\$t" --expire "\$exp" >/dev/null
    echo "made expiry \$u!\$t \$(date -d @\$exp +%F)"
  fi
  proxmox-backup-manager acl update "/datastore/\$st/\$t" DatastoreBackup --auth-id "\$u!\$t" >/dev/null
done
# DR (V-08): Site B's tenant-A token restores what Site A backed up. PBS shows a DatastoreBackup
# token only the groups it owns, so it gets DatastoreReader on that namespace (read and restore;
# no prune, no delete). Its own backups stay DatastoreBackup.
for t in tenant-a tenant-b; do
  for id in "cloudref-site-b@pbs" "cloudref-site-b@pbs!\$t"; do
    proxmox-backup-manager acl update "/datastore/\$st/\$t" DatastoreReader --auth-id "\$id" >/dev/null
  done
done
for t in tenant-a tenant-b; do
  id="cloud-ref-\$t"
  if proxmox-backup-manager prune-job list --output-format json | grep -q "\"id\":\"\$id\""; then
    proxmox-backup-manager prune-job update "\$id" --schedule daily --keep-daily 7 --keep-weekly 4 --keep-monthly 3 >/dev/null
  else
    proxmox-backup-manager prune-job create "\$id" --store \$st --ns "\$t" --schedule daily --keep-daily 7 --keep-weekly 4 --keep-monthly 3 --comment "cloud-ref: \$t retention" >/dev/null
    echo "made prune-job \$id"
  fi
done
proxmox-backup-manager datastore update \$st --gc-schedule daily >/dev/null
proxmox-backup-manager verify-job list --output-format json | grep -q '"id":"cloud-ref-weekly"' \
  || { proxmox-backup-manager verify-job create cloud-ref-weekly --store \$st --schedule weekly --ignore-verified true --outdated-after 30 --comment "cloud-ref: weekly chunk verification" >/dev/null; echo "made verify-job cloud-ref-weekly"; }
echo "fingerprint=\$(proxmox-backup-manager cert info | sed -n 's/^Fingerprint (sha256): //p')"
CFG
}

stage_pbs_tenants() {
  require_root
  require_pve
  [[ "$(site_name)" == site-b ]] || die "pbs-b lives on Site B: run pbs-tenants there"
  [[ -s "$HP_KEY" ]] || die "no host-plane admin key: run the host-plane stage first"
  local r line site t v fp
  install -d -m 700 "$PBS_SECRET_DIR"
  r=$(pbs_tenants_cfg | hp_ssh "$PBS_HOST") || die "pbs-b: tenant config failed"
  while read -r line; do
    case "$line" in
      secret\ *)
        read -r _ site t v <<<"$line"
        ( umask 077; printf '%s\n' "$v" > "$PBS_SECRET_DIR/$site-$t.secret" ); v=""
        log OK "token cloudref-$site@pbs!$t created; secret waiting for pbs-keys.sh $site" ;;
      made\ *) log OK "pbs-b: ${line#made }" ;;
    esac
  done <<<"$r"
  r=$(printf '%s\n' "$r" | grep -v '^secret ')
  fp=$(printf '%s\n' "$r" | sed -n 's/^fingerprint=//p')
  [[ "$fp" =~ ^([0-9a-f]{2}:){31}[0-9a-f]{2}$ ]] || die "pbs-b: no certificate fingerprint"
  cat <<NEXT
[OK] pbs-tenants done: datastore $PBS_STORE, namespaces tenant-a tenant-b, tokens with DatastoreBackup on
     their own namespace, prune daily (7/4/3), GC daily, verify weekly. pbs-b fingerprint: $fp
Next: lab/workstation/pbs-keys.sh site-a ; lab/workstation/pbs-keys.sh site-b
NEXT
}

# --- pbs-rotate / pbs-operator (card pbs-token-rotation) -----------------------------------
# pbs-rotate: regenerates the secrets of pbs-b's tenant tokens in place (PBS keeps their ACLs)
# when at most ROTATE_WITHIN_DAYS (14) are left, or all with ROTATE_FORCE=1, with a new expiry
# of TOKEN_DAYS. The new secrets wait in /root/cloud-ref/pbs/ (0600) for pbs-keys.sh, which
# moves them into the Keychain and rewrites each host's storage password; until then the
# hosts' backups fail (run pbs-keys.sh for both sites right after).
PBS_PAIRS="site-a:tenant-a site-a:tenant-b site-b:tenant-a site-b:tenant-b"
pbs_rotate_cfg() { # within force days -> script for pbs-b
  cat <<CFG
set -eu
within=$1; force=$2; days=$3
for pair in $PBS_PAIRS; do
  site=\${pair%:*}; t=\${pair#*:}; u="cloudref-\$site@pbs"
  info=\$(proxmox-backup-manager user list-tokens "\$u" --output-format json | python3 -c 'import json,sys; t=next((t for t in json.load(sys.stdin) if t["tokenid"] == sys.argv[1]), None); print("missing" if t is None else t.get("expire", 0))' "\$u!\$t")
  [ "\$info" != missing ] || { echo "missing \$u!\$t"; continue; }
  left=\$(( (info - \$(date +%s)) / 86400 ))
  if [ "\$force" != 1 ] && [ "\$info" -gt 0 ] && [ "\$left" -gt "\$within" ]; then echo "keep \$u!\$t \$left"; continue; fi
  acl0=\$(proxmox-backup-manager acl list --output-format json | python3 -c 'import json,sys; print(sorted((a["path"], a["roleid"]) for a in json.load(sys.stdin) if a["ugid"] == sys.argv[1]))' "\$u!\$t")
  exp=\$(( \$(date +%s) + days * 86400 ))
  # PBS returns the new secret as "secret" (create returns "value"): no secret, no rotation claimed.
  v=\$(proxmox-backup-debug api set "/access/users/\$u/token/\$t" --regenerate true --expire "\$exp" --output-format json | python3 -c 'import json,sys; d=json.load(sys.stdin) or {}; print(d.get("secret") or d.get("value") or "")')
  [ -n "\$v" ] || { echo "nosecret \$u!\$t"; continue; }
  echo "secret \$site \$t \$v"; v=
  acl1=\$(proxmox-backup-manager acl list --output-format json | python3 -c 'import json,sys; print(sorted((a["path"], a["roleid"]) for a in json.load(sys.stdin) if a["ugid"] == sys.argv[1]))' "\$u!\$t")
  now=\$(proxmox-backup-manager user list-tokens "\$u" --output-format json | python3 -c 'import json,sys; print(next(t.get("expire", 0) for t in json.load(sys.stdin) if t["tokenid"] == sys.argv[1]))' "\$u!\$t")
  [ "\$acl0" = "\$acl1" ] && echo "aclsame \$u!\$t" || echo "aclchanged \$u!\$t"
  echo "rotated \$u!\$t \$now"
done
CFG
}

stage_pbs_rotate() {
  require_root
  require_pve
  [[ "$(site_name)" == site-b ]] || die "pbs-b lives on Site B: run pbs-rotate there"
  local within=${ROTATE_WITHIN_DAYS:-14} force=${ROTATE_FORCE:-0} r line site t v n=0 bad=0 tok f
  [[ "$within" =~ ^[0-9]+$ ]] || die "ROTATE_WITHIN_DAYS must be a number of days"
  [[ "$TOKEN_DAYS" =~ ^[0-9]+$ ]] && (( TOKEN_DAYS >= 1 && TOKEN_DAYS <= 90 )) || die "TOKEN_DAYS must be 1-90"
  install -d -m 700 "$PBS_SECRET_DIR"
  for f in "$PBS_SECRET_DIR"/site-*.secret; do
    [[ -e "$f" ]] && die "a secret still waits in $f: run pbs-keys.sh first"
  done
  r=$(pbs_rotate_cfg "$within" "$force" "$TOKEN_DAYS" | hp_ssh "$PBS_HOST") || die "pbs-b: rotation failed"
  while read -r line; do
    case "$line" in
      secret\ *)
        read -r _ site t v <<<"$line"
        ( umask 077; printf '%s\n' "$v" > "$PBS_SECRET_DIR/$site-$t.secret" ); v="" ;;
      rotated\ *) read -r _ tok v <<<"$line"; log OK "$tok rotated: new secret, expires $(date -d "@$v" +%F)"; n=$((n + 1)) ;;
      keep\ *) read -r _ tok v <<<"$line"; log INFO "$tok: $v days left, not rotated (threshold $within)" ;;
      aclchanged\ *) log FAIL "${line#aclchanged }: ACLs changed during rotation"; bad=1 ;;
      nosecret\ *) log FAIL "${line#nosecret }: PBS returned no secret (the token may be regenerated: re-run with ROTATE_FORCE=1)"; bad=1 ;;
      missing\ *) log FAIL "${line#missing }: no such token (run pbs-tenants)"; bad=1 ;;
    esac
  done <<<"$r"
  logger -t cloud-ref-token-rotation -p auth.notice "rotated $n pbs-b token(s)"
  (( bad == 0 )) || die "pbs-rotate finished with errors"
  cat <<NEXT
[OK] pbs-rotate done: $n pbs-b token(s) rotated. The old secrets no longer work; backups fail until:
  lab/workstation/pbs-keys.sh site-a ; lab/workstation/pbs-keys.sh site-b
NEXT
}

# pbs-operator: a named operator login for the PBS UI (Admin on /), reached over wg-oob only.
# PBS's CLI and API take passwords only as arguments, so the password is set as a SHA-512 crypt
# hash in pbs-b's shadow.json (keyed by the user name without realm; PBS itself writes yescrypt,
# and its crypt() check accepts both) under PBS's own lock (openssl reads it from stdin), and
# proven by a login through PBS's API (password on stdin). A generated password waits in
# /root/cloud-ref/pbs/operator.password (0600) for pbs-operator.sh, which moves it into the
# Keychain. Re-runs never change a working login (PBS_OPERATOR_RESET=1 sets a new password).
# TOTP is enrolled by the operator in the UI; the count of TFA entries is reported.
pbs_operator_cfg() { # -> script for pbs-b; a preamble sets pw and SETPW (all of it is ssh's stdin)
  cat <<'CFG'
set -eu
u=operator@pbs
proxmox-backup-manager user list --output-format json | grep -q "\"userid\":\"$u\"" \
  || { proxmox-backup-debug api create /access/users --userid "$u" --comment "cloud-ref operator (UI, over wg-oob)" >/dev/null; echo "made user $u"; }
proxmox-backup-manager acl update / Admin --auth-id "$u" >/dev/null
if [ "${SETPW:-0}" = 1 ] && [ -n "$pw" ]; then
  h=$(printf '%s' "$pw" | openssl passwd -6 -stdin)
  ( flock 9
    H="$h" python3 -c '
import json, os
p = "/etc/proxmox-backup/shadow.json"
d = json.load(open(p)); d.pop("operator@pbs", None); d["operator"] = os.environ["H"]   # keyed by name, no realm
tmp = p + ".tmp"
with open(tmp, "w") as f: json.dump(d, f)
os.chmod(tmp, 0o600); os.replace(tmp, p)'
  ) 9>/etc/proxmox-backup/shadow.json.lock
  echo "password set"
fi
code=skipped
if [ -n "$pw" ]; then
  code=$(printf '%s' "$pw" | python3 -c '
import json, ssl, sys, urllib.parse, urllib.request
pw = sys.stdin.read()
ctx = ssl._create_unverified_context()   # localhost, PBS self-signed
body = urllib.parse.urlencode({"username": "operator@pbs", "password": pw}).encode()
try:
    r = urllib.request.urlopen(urllib.request.Request("https://127.0.0.1:8007/api2/json/access/ticket", data=body), context=ctx, timeout=10)
    print(r.status if "ticket" in json.load(r).get("data", {}) else "noticket")
except Exception as e:
    print(getattr(e, "code", type(e).__name__))')
fi
echo "login=$code"
pw=
echo "tfa=$(python3 -c 'import json; d=json.load(open("/etc/proxmox-backup/tfa.json")); u=d.get("users", {}).get("operator@pbs", {}); print(sum(len(v) for v in u.values() if isinstance(v, list)))' 2>/dev/null || echo 0)"
CFG
}

stage_pbs_operator() {
  require_root
  require_pve
  [[ "$(site_name)" == site-b ]] || die "pbs-b lives on Site B: run pbs-operator there"
  install -d -m 700 "$PBS_SECRET_DIR"
  local f="$PBS_SECRET_DIR/operator.password" pw="" r setpw=0 has
  # A password is set only when operator@pbs has none yet (or PBS_OPERATOR_RESET=1), or when a
  # generated one still waits for pbs-operator.sh: re-runs never change a working login.
  has=$(printf '%s\n' "python3 -c 'import json; print(1 if \"operator\" in json.load(open(\"/etc/proxmox-backup/shadow.json\")) else 0)'" | hp_ssh "$PBS_HOST") \
    || die "pbs-b: cannot read the operator state"
  if [[ -s "$f" ]]; then pw=$(cat "$f"); [[ "$has" == 1 ]] || setpw=1
  elif [[ "$has" != 1 || "${PBS_OPERATOR_RESET:-0}" == 1 ]]; then pw=$(openssl rand -base64 24 | tr -d '/+=\n'); setpw=1
  fi
  # The password travels inside the script text, which is ssh's stdin (never an argument).
  r=$( { printf 'SETPW=%s\n' "$setpw"; printf "pw=\$(cat <<'CRPW'\n%s\nCRPW\n)\n" "$pw"; pbs_operator_cfg; } | hp_ssh "$PBS_HOST" ) \
    || die "pbs-b: operator setup failed"
  printf '%s\n' "$r" | grep -E '^(made|password)' | sed 's/^/[OK] pbs-b: /' || true
  if [[ -n "$pw" ]]; then
    [[ "$(printf '%s\n' "$r" | sed -n 's/^login=//p')" == 200 ]] || die "operator@pbs cannot log in ($(printf '%s\n' "$r" | sed -n 's/^login=//p'))"
    ( umask 077; printf '%s\n' "$pw" > "$f" )
    log OK "operator@pbs: login proven; password waits in $f for pbs-operator.sh"
  else
    log OK "operator@pbs: password unchanged (in the Keychain; PBS_OPERATOR_RESET=1 sets a new one)"
  fi
  pw=""
  log OK "operator@pbs: Admin on /; TOTP entries: $(printf '%s\n' "$r" | sed -n 's/^tfa=//p')"
  cat <<NEXT
[OK] pbs-operator done. From the workstation: lab/workstation/pbs-operator.sh (password -> Keychain),
     then log in at https://10.90.252.20:8007 (over wg-oob) and enrol TOTP (user menu -> TFA).
NEXT
}

stage_pbs_storage() { # stdin: "<tenant> <token secret>" lines (from pbs-keys.sh); env PBS_FINGERPRINT
  require_root
  require_pve
  local site t id u secret vmids want line n=0
  site=$(site_name)
  [[ "$PBS_FINGERPRINT" =~ ^([0-9a-f]{2}:){31}[0-9a-f]{2}$ ]] || die "PBS_FINGERPRINT (pbs-b's sha256 fingerprint) is required"
  declare -A secrets=()
  while read -r t secret; do
    [[ -n "${t:-}" ]] || continue
    secrets[$t]=$secret
  done
  while read -r t; do
    id="pbs-$t"; u="cloudref-$site@pbs!$t"
    # The token secret never goes on a command line: the storage is added disabled without a
    # password (add would otherwise want --password, and deletes any .pw file it finds), the
    # secret is written to its .pw file, then the storage is enabled (set leaves the .pw alone).
    # storage.cfg may not exist at all (a host on PVE's default storages): ask PVE instead.
    # /etc/pve/priv/storage must exist before the add, or the generated key can't be stored.
    install -d -m 700 /etc/pve/priv/storage
    if ! pvesh get "/storage/$id" >/dev/null 2>&1; then
      [[ -n "${secrets[$t]:-}" ]] || die "$id: no token secret on stdin (run lab/workstation/pbs-keys.sh $site)"
      pvesm add pbs "$id" --server "$PBS_HOST" --datastore "$PBS_STORE" --namespace "$t" \
        --username "$u" --fingerprint "$PBS_FINGERPRINT" --encryption-key autogen \
        --content backup --prune-backups keep-all=1 --disable 1 >/dev/null
      log OK "storage $id: pbs-b $PBS_STORE/$t as $u, fingerprint pinned, client-side key generated"
    else
      pvesm set "$id" --fingerprint "$PBS_FINGERPRINT" >/dev/null
    fi
    if [[ -n "${secrets[$t]:-}" ]]; then
      install -d -m 700 /etc/pve/priv/storage
      ( umask 077; printf '%s\n' "${secrets[$t]}" > "/etc/pve/priv/storage/$id.pw" )
      secrets[$t]=""
    fi
    [[ -s "/etc/pve/priv/storage/$id.pw" ]] || die "$id: no token secret (run lab/workstation/pbs-keys.sh $site)"
    pvesm set "$id" --disable 0 >/dev/null
    [[ -s "/etc/pve/priv/storage/$id.enc" ]] || die "$id: no client-side encryption key"
    pvesm status --storage "$id" 2>/dev/null | awk 'NR > 1 {print $3}' | grep -qx active || die "$id: storage not active (token, fingerprint or E-01 path)"
    # Daily job for this tenant's VMs on this site (by tenant tag; re-run after adding VMs).
    vmids=$(pvesh get /cluster/resources --type vm --output-format json | python3 -c '
import json, sys
t = sys.argv[1]
print(",".join(sorted(str(r["vmid"]) for r in json.load(sys.stdin)
      if t in (r.get("tags") or "").split(";") and "cloud-ref" in (r.get("tags") or "").split(";") and not r.get("template"))))' "$t")
    if [[ -n "$vmids" ]]; then
      if pvesh get "/cluster/backup/cloud-ref-$t" >/dev/null 2>&1; then
        pvesh set "/cluster/backup/cloud-ref-$t" --vmid "$vmids" --storage "$id" --schedule "$PBS_BACKUP_TIME" --mode snapshot --enabled 1 >/dev/null
      else
        pvesh create /cluster/backup --id "cloud-ref-$t" --vmid "$vmids" --storage "$id" --schedule "$PBS_BACKUP_TIME" \
          --mode snapshot --enabled 1 --comment "cloud-ref: $t daily to pbs-b (RPO 24 h)" >/dev/null
        log OK "backup job cloud-ref-$t: VMs $vmids daily at $PBS_BACKUP_TIME to $id"
      fi
    fi
    n=$((n + 1))
  done < <(pbs_tenants "$site")
  log OK "pbs-storage done on $(hostname -s) ($site): $n tenant storage(s)"
}

# --- audit-upload: host journals -> audit-sink-b (both sites) --------------------------
# systemd-journal-upload over plain HTTP: Site A reaches audit-sink-b through the E-01
# wg-oob peer and msp_oob, Site B over vmbr91. WireGuard authenticates the path from Site A.
stage_audit_upload() {
  require_root
  require_pve
  ensure_pkg systemd-journal-remote libgcrypt20
  # Forward Secure Sealing on this host's own journal (F-34): journald is the only writer and
  # writes in real time, so the seal epochs hold. The verification key goes to
  # fetch-fss-key.sh (Keychain), never printed; the sealing key stays and evolves here.
  local fss key
  fss="/var/log/journal/$(cat /etc/machine-id)/fss"
  [[ -d /var/log/journal ]] || die "no persistent journal (/var/log/journal): sealing needs one"
  if [[ ! -s "$fss" ]]; then
    install -d -m 700 "$FSS_DIR"
    key=$(journalctl --setup-keys --interval=15min </dev/null 2>/dev/null) || key=""
    [[ -n "$key" && -s "$fss" ]] || die "journalctl --setup-keys did not produce an FSS key"
    ( umask 077; printf '%s\n' "$key" > "$FSS_DIR/host.verify" )
    key=""
    journalctl --rotate >/dev/null 2>&1   # the next file is the first sealed one
    log OK "journal sealing (FSS, 15 min epochs) on $(hostname -s); verification key waiting for fetch-fss-key.sh"
  fi
  systemd-analyze cat-config systemd/journald.conf 2>/dev/null | grep -qE '^Seal=(no|false|0)' \
    && die "journald has Seal=no configured: host sealing would be off"
  local f=/etc/systemd/journal-upload.conf.d/cloud-ref.conf want
  want=$(printf '# Managed by bootstrap-pve-host.sh (stage audit-upload)\n[Upload]\nURL=http://10.90.252.21:19532\n')
  install -d -m 0755 /etc/systemd/journal-upload.conf.d
  if [[ "$(cat "$f" 2>/dev/null)" != "$want" ]]; then
    printf '%s\n' "$want" > "$f"
    log OK "journal upload to audit-sink-b (10.90.252.21:19532)"
  fi
  # First start only: begin at the current end of the journal, not at the oldest entry. The
  # host keeps its own history; uploading weeks of it at once would fill audit-sink-b (F-29).
  local st=/var/lib/private/systemd/journal-upload/state cur
  if [[ ! -s "$st" ]]; then
    cur=$(journalctl -n 1 -o export 2>/dev/null | sed -n 's/^__CURSOR=//p')
    [[ -n "$cur" ]] || die "could not read the current journal cursor"
    install -d -m 0700 "$(dirname "$st")"
    printf 'LAST_CURSOR=%s\n' "$cur" > "$st"
    log OK "upload starts at the current end of the journal (earlier entries stay on this host)"
  fi
  # The uploader must outlast any sink outage: the stock unit gives up after five quick
  # failures and then ships nothing until someone notices (F-33).
  local d=/etc/systemd/system/systemd-journal-upload.service.d
  want=$(printf '# Managed by bootstrap-pve-host.sh (stage audit-upload)\n[Unit]\nStartLimitIntervalSec=0\n[Service]\nRestart=always\nRestartSec=10s\n')
  install -d -m 0755 "$d"
  if [[ "$(cat "$d/cloud-ref.conf" 2>/dev/null)" != "$want" ]]; then
    printf '%s\n' "$want" > "$d/cloud-ref.conf"
    systemctl daemon-reload
    log OK "journal upload retries every 10 s without a start limit"
  fi
  systemctl reset-failed systemd-journal-upload >/dev/null 2>&1 || true
  systemctl enable systemd-journal-upload >/dev/null 2>&1
  systemctl restart systemd-journal-upload
  sleep 5
  systemctl is-active --quiet systemd-journal-upload || die "systemd-journal-upload is not running: $(journalctl -u systemd-journal-upload -n 3 --no-pager -q | tail -1)"
  log OK "systemd-journal-upload active on $(hostname -s)"
}

# --- rotate-tokens: new secret, new expiry, same token and ACLs (token-rotation card) ----
# `pveum user token modify --regenerate` replaces the secret in place: the token ID, its
# privsep flag and its ACLs stay, the old secret stops working at once. Rotates the kit
# tokens that expire within ROTATE_WITHIN_DAYS (default TOKEN_WARN_DAYS), or all of them
# with ROTATE_FORCE=1. Refuses while an earlier secret still waits for fetch-tokens.sh.
token_acls() { # userid -> the token's ACL entries, sorted
  pveum acl list --output-format json | python3 -c '
import json, sys
for a in sorted(json.load(sys.stdin), key=lambda a: (a["path"], a["roleid"])):
    if a.get("type") == "token" and a.get("ugid") == sys.argv[1]:
        print(a["path"], a["roleid"], a.get("propagate"))' "$1!$TOKEN_ID"
}
stage_rotate_tokens() {
  require_root
  require_pve
  local within=${ROTATE_WITHIN_DAYS:-$TOKEN_WARN_DAYS} force=${ROTATE_FORCE:-0} u state exp days acl0 acl1 n=0
  [[ "$within" =~ ^[0-9]+$ ]] || die "ROTATE_WITHIN_DAYS must be a number of days"
  [[ "$TOKEN_DAYS" =~ ^[0-9]+$ ]] && (( TOKEN_DAYS >= 1 && TOKEN_DAYS <= TOKEN_MAX_DAYS )) \
    || die "TOKEN_DAYS must be 1-$TOKEN_MAX_DAYS (got '$TOKEN_DAYS')"
  for u in $KIT_TOKEN_USERS; do
    [[ ! -e "$TOKEN_DIR/$u!$TOKEN_ID.secret" ]] \
      || die "a secret for $u!$TOKEN_ID still waits on the host: run fetch-tokens.sh first"
  done
  for u in $KIT_TOKEN_USERS; do
    state=$(token_state "$u")
    [[ "$state" != missing ]] || die "$u!$TOKEN_ID does not exist: run the tokens stage"
    exp=${state% *}
    days=$(( (exp - $(date +%s)) / 86400 ))
    if [[ "$force" != 1 ]] && (( exp > 0 && days > within )); then
      log INFO "$u!$TOKEN_ID: $days days left, not rotated (threshold $within)"
      continue
    fi
    acl0=$(token_acls "$u")
    exp=$(( $(date +%s) + TOKEN_DAYS * 86400 ))
    pveum user token modify "$u" "$TOKEN_ID" --regenerate 1 --expire "$exp" --output-format json | store_secret "$u"
    state=$(token_state "$u")
    [[ "${state% *}" == "$exp" && "${state#* }" == 1 ]] || die "$u!$TOKEN_ID: expiry/privsep not as set after rotation ($state)"
    acl1=$(token_acls "$u")
    [[ "$acl0" == "$acl1" ]] || die "$u!$TOKEN_ID: ACLs changed during rotation"
    log OK "$u!$TOKEN_ID rotated: new secret, expires $(date -d "@$exp" +%F), $(printf '%s\n' "$acl1" | grep -c .) ACL(s) unchanged"
    n=$((n + 1))
  done
  logger -t cloud-ref-token-rotation -p auth.notice "rotated $n kit token(s) on $(hostname -s)"
  cat <<NEXT
[OK] rotate-tokens done on $(hostname -s) ($(site_name)): $n token(s) rotated. The old secrets no longer work.
From the workstation:
  lab/workstation/fetch-tokens.sh $(site_name)     (Keychain update, new secret proven, host copy deleted)
  lab/verify/tokens-check.sh $(site_name)
NEXT
}

# --- sdn: guest trunk vmbr90, VLAN zone, tenant VNets, VNet ACLs (INV-05) ---------------
# vmbr90 is VLAN-aware with no physical port, no host address and IPv6 off: the host has no
# presence on guest networks. The VLAN zone puts one VNet per tenant VLAN on it (third
# octet = VLAN ID). PVE 9.3 pools hold only VMs and storage, so the tenant boundary on
# networks is the ACL on /sdn/zones/<zone>/<vnet>, granted here once the VNets exist.
# Each tenant VNet carries an ACL for its own tenant's token only: vnetta (110) and vnetadr
# (210) for tofu-tenant, vnettb (120) for tofu-tenant-b. Test 1 proves each tenant token gets
# 403 on the other tenant's VNet.

SDN_ZONE="cloudref"
GUEST_BRIDGE="vmbr90"
NET_IF_FILE="/etc/network/interfaces"
NET_MARKER="#cloud-ref: guest trunk (sdn stage). No physical port, no host IP, IPv6 off."

sdn_vnets() { # site -> "vnet:tag:alias:token user with SDN.Use" lines
  case "$1" in
    site-a) printf '%s\n' "vnetta:110:tenant-a (C3):tofu-tenant@pve" "vnettb:120:tenant-b (C2):tofu-tenant-b@pve" ;;
    # vnetbdr: tenant B's DR copy (dmz-ingress-site-b), restored by the host admin only: no token ACL.
    site-b) printf '%s\n' "vnetadr:210:tenant-a DR (C3):tofu-tenant@pve" "vnetbdr:220:tenant-b DR (C2):" ;;
  esac
}

host_net_fingerprint() { # what must not change when vmbr90/vmbr91 are added
  { ip -4 -o addr show | grep -v -e ' vnet' -e " $GUEST_BRIDGE" -e " $HP_BRIDGE" | awk '{print $2, $4}'
    ip -4 route show default; ip -6 route show default
  } | sort
}

ensure_guest_bridge() {
  if grep -qx "auto $GUEST_BRIDGE" "$NET_IF_FILE"; then
    grep -qxF "$NET_MARKER" "$NET_IF_FILE" \
      || die "$GUEST_BRIDGE is already defined in $NET_IF_FILE but not by this stage: check it by hand"
    return 1 # nothing to do
  fi
  [[ ! -e /etc/network/interfaces.new ]] \
    || die "/etc/network/interfaces.new exists: apply or revert the pending network changes in the GUI first"
  if ifquery -a -c 2>&1 | grep -qiE '\[ *fail *\]'; then
    die "running network config differs from $NET_IF_FILE (ifquery -a -c): a reload would apply more than $GUEST_BRIDGE"
  fi
  ip link show "$GUEST_BRIDGE" >/dev/null 2>&1 && die "$GUEST_BRIDGE exists at runtime but not in $NET_IF_FILE"

  local before after backup
  before=$(host_net_fingerprint)
  backup="$NET_IF_FILE.cloud-ref-$(date -u +%Y%m%dT%H%M%SZ)"
  cp -p "$NET_IF_FILE" "$backup"
  cat >> "$NET_IF_FILE" <<IFACE

auto $GUEST_BRIDGE
iface $GUEST_BRIDGE inet manual
	bridge-ports none
	bridge-stp off
	bridge-fd 0
	bridge-vlan-aware yes
	bridge-vids 2-4094
	post-up sysctl -q -w net.ipv6.conf.$GUEST_BRIDGE.disable_ipv6=1
$NET_MARKER
IFACE
  if ! ifreload -a; then
    cp -p "$backup" "$NET_IF_FILE"; ifreload -a || true
    die "ifreload failed; restored $NET_IF_FILE from $backup"
  fi
  after=$(host_net_fingerprint)
  if [[ "$before" != "$after" ]]; then
    cp -p "$backup" "$NET_IF_FILE"; ifreload -a || true
    die "host addresses or default routes changed during the reload; restored $NET_IF_FILE from $backup"
  fi
  log OK "$GUEST_BRIDGE added (backup $backup); host addresses and routes unchanged"
  return 0
}

sdn_get() { pvesh get "$1" --output-format json 2>/dev/null || echo '[]'; }

# PVE writes SDN bridges to /etc/network/interfaces.d/sdn; ifupdown2 only reads it through a
# `source` line, which some installs lack (Site B did, so its VNets never came up; F-24).
# Added with the same guard as vmbr90, and only if the directory holds nothing but the
# SDN file, so the line can't pull in anything else.
ensure_sdn_source() {
  grep -qE '^[[:space:]]*source(-directory)?[[:space:]]+/etc/network/interfaces\.d' "$NET_IF_FILE" && return 1
  local extra before after backup
  extra=$(find /etc/network/interfaces.d -mindepth 1 -maxdepth 1 ! -name sdn 2>/dev/null | tr '\n' ' ')
  [[ -z "$extra" ]] || die "/etc/network/interfaces.d holds more than the SDN file ($extra): add the source line by hand"
  [[ ! -e /etc/network/interfaces.new ]] \
    || die "/etc/network/interfaces.new exists: apply or revert the pending network changes in the GUI first"
  before=$(host_net_fingerprint)
  backup="$NET_IF_FILE.cloud-ref-$(date -u +%Y%m%dT%H%M%SZ)-source"
  cp -p "$NET_IF_FILE" "$backup"
  printf '\nsource /etc/network/interfaces.d/*\n' >> "$NET_IF_FILE"
  if ! ifreload -a; then
    cp -p "$backup" "$NET_IF_FILE"; ifreload -a || true
    die "ifreload failed; restored $NET_IF_FILE from $backup"
  fi
  after=$(host_net_fingerprint)
  if [[ "$before" != "$after" ]]; then
    cp -p "$backup" "$NET_IF_FILE"; ifreload -a || true
    die "host addresses or default routes changed during the reload; restored $NET_IF_FILE from $backup"
  fi
  log OK "added 'source /etc/network/interfaces.d/*' to $NET_IF_FILE (backup $backup); host addresses and routes unchanged"
  return 0
}

# The host must not be a router on guest networks (RFC F-22). PVE creates the VNet bridges
# with an IPv6 link-local address, and with the host's global forwarding on (an operator
# environment may need it on vmbr0, F-18) a guest without its own firewall could use that
# address as next hop and send IPv6 out of the host's uplink. IPv6 off and IPv4 forwarding
# off on vmbr90 and every kit VNet bridge; udev applies the file again whenever a bridge is
# recreated (SDN apply, boot). Writing net.ipv4.ip_forward resets per-interface IPv4
# forwarding, so the check below verifies the running state, not the file.
GUEST_SYSCTL="/etc/sysctl.d/90-cloud-ref-guest-nets.conf"
ensure_guest_net_sysctl() { # site
  local tmp ifc
  tmp=$(mktemp)
  {
    echo "# cloud-ref sdn stage: the host is not a router on guest networks (RFC F-22)."
    for ifc in "$GUEST_BRIDGE" $(sdn_vnets "$1" | cut -d: -f1); do
      echo "net.ipv6.conf.$ifc.disable_ipv6 = 1"
      echo "net.ipv4.conf.$ifc.forwarding = 0"
    done
  } > "$tmp"
  if ! cmp -s "$tmp" "$GUEST_SYSCTL" 2>/dev/null; then
    install -m 0644 "$tmp" "$GUEST_SYSCTL"
    log OK "wrote $GUEST_SYSCTL"
  fi
  rm -f "$tmp"
  # ifupdown2 sets forwarding=1 on every bridge with an address, a VLAN upper or no inet
  # method, on every (re)load, SDN apply included, after udev applied the file (F-35). Its
  # if-up.d hooks run after its own modules, so the hook puts the file's values back.
  local hook=/etc/network/if-up.d/cloud-ref-guest-nets
  tmp=$(mktemp)
  cat > "$tmp" <<HOOK
#!/bin/sh
# Managed by bootstrap-pve-host.sh (stage sdn): the host is not a router on guest networks
# (RFC F-22). ifupdown2 forces forwarding=1 on bridges on every (re)load (F-35).
grep -q "\\.\$IFACE\\." "$GUEST_SYSCTL" 2>/dev/null || exit 0
sysctl -q -e -p "$GUEST_SYSCTL" >/dev/null 2>&1 || true
HOOK
  if ! cmp -s "$tmp" "$hook" 2>/dev/null; then install -m 0755 "$tmp" "$hook"; log OK "ifupdown2 hook $hook"; fi
  rm -f "$tmp"
  sysctl -q -p "$GUEST_SYSCTL" >/dev/null
}

stage_sdn() {
  require_root
  require_pve
  local site node ifc changed=0
  site=$(site_name)
  [[ "$site" == site-a || "$site" == site-b ]] || die "WG_OOB_ADDR must identify the site (10.90.253.1 or .2)"
  node=$(hostname -s)
  for u in $KIT_TOKEN_USERS; do
    [[ "$(token_state "$u")" != "missing" ]] || die "$u!$TOKEN_ID not found: run the tokens stage first"
  done

  ensure_guest_bridge && changed=1
  ensure_sdn_source && changed=1

  # Zone
  local zone_bridge
  zone_bridge=$(sdn_get /cluster/sdn/zones | python3 -c 'import json,sys
for z in json.load(sys.stdin):
    if z["zone"] == sys.argv[1]: print(z.get("type", "") + ":" + z.get("bridge", "")); break' "$SDN_ZONE")
  if [[ -z "$zone_bridge" ]]; then
    pvesh create /cluster/sdn/zones --zone "$SDN_ZONE" --type vlan --bridge "$GUEST_BRIDGE" --nodes "$node" --ipam pve
    log OK "zone $SDN_ZONE (vlan on $GUEST_BRIDGE)"
    changed=1
  elif [[ "$zone_bridge" != "vlan:$GUEST_BRIDGE" ]]; then
    die "zone $SDN_ZONE exists as $zone_bridge, expected vlan:$GUEST_BRIDGE"
  fi

  # VNets
  local vnet tag alias acl have
  while IFS=: read -r vnet tag alias acl; do
    have=$(sdn_get /cluster/sdn/vnets | python3 -c 'import json,sys
for v in json.load(sys.stdin):
    if v["vnet"] == sys.argv[1]: print(v.get("zone", "") + ":" + str(v.get("tag", ""))); break' "$vnet")
    if [[ -z "$have" ]]; then
      pvesh create /cluster/sdn/vnets --vnet "$vnet" --zone "$SDN_ZONE" --tag "$tag" --alias "$alias"
      log OK "vnet $vnet (VLAN $tag, $alias)"
      changed=1
    elif [[ "$have" != "$SDN_ZONE:$tag" ]]; then
      die "vnet $vnet exists as $have, expected $SDN_ZONE:$tag"
    fi
  done < <(sdn_vnets "$site")

  if [[ $changed -eq 1 ]] || pvesh get /cluster/sdn/vnets --pending 1 --output-format json 2>/dev/null | grep -q '"state"'; then
    local before
    before=$(host_net_fingerprint)
    pvesh set /cluster/sdn
    sleep 3
    [[ "$before" == "$(host_net_fingerprint)" ]] \
      || log WARN "host addresses or default routes changed after the SDN apply: check now"
    log OK "SDN applied"
  fi

  # ACLs: VNets exist now.
  while IFS=: read -r vnet tag alias acl; do
    [[ -z "$acl" ]] || grant "/sdn/zones/$SDN_ZONE/$vnet" CloudRefNet "$acl"
  done < <(sdn_vnets "$site")
  grant "/sdn/zones/localnetwork/$GUEST_BRIDGE" CloudRefNet tofu-platform@pve

  while IFS=: read -r vnet tag alias acl; do
    ip link show "$vnet" >/dev/null 2>&1 || die "vnet bridge $vnet is not up after the SDN apply (check the source line in $NET_IF_FILE and the SDN task log)"
  done < <(sdn_vnets "$site")
  ensure_guest_net_sysctl "$site"

  # Actual state
  ip -d link show "$GUEST_BRIDGE" | grep -q 'vlan_filtering 1' || die "$GUEST_BRIDGE is not VLAN-aware"
  [[ -z "$(ip -o addr show dev "$GUEST_BRIDGE")" ]] || die "$GUEST_BRIDGE carries an address: $(ip -o addr show dev "$GUEST_BRIDGE" | awk '{print $4}' | tr '\n' ' ')"
  [[ "$(sysctl -n "net.ipv6.conf.$GUEST_BRIDGE.disable_ipv6")" == "1" ]] || die "IPv6 is not disabled on $GUEST_BRIDGE"
  if ip -o link show master "$GUEST_BRIDGE" | grep -vE ' (vnet|tap|fwpr|veth)' | grep -q .; then
    die "$GUEST_BRIDGE has a physical port: $(ip -o link show master "$GUEST_BRIDGE" | awk -F': ' '{print $2}' | tr '\n' ' ')"
  fi
  while IFS=: read -r vnet tag alias acl; do
    ip link show "$vnet" >/dev/null 2>&1 || die "vnet bridge $vnet is not up after the SDN apply"
  done < <(sdn_vnets "$site")
  for ifc in "$GUEST_BRIDGE" $(sdn_vnets "$site" | cut -d: -f1); do
    [[ -z "$(ip -o addr show dev "$ifc")" ]] || die "$ifc still carries an address: $(ip -o addr show dev "$ifc" | awk '{print $4}' | tr '\n' ' ')"
    [[ "$(sysctl -n "net.ipv4.conf.$ifc.forwarding")" == "0" ]] || die "IPv4 forwarding is on for $ifc"
  done

  cat <<NEXT
[OK] sdn stage done on $node ($site): $GUEST_BRIDGE (VLAN-aware, no port, no address, IPv6 off),
     zone $SDN_ZONE, VNets $(sdn_vnets "$site" | cut -d: -f1,2 | tr '\n' ' ')
     host not a router on guest networks: no address, IPv6 off, IPv4 forwarding off ($GUEST_SYSCTL)
     tenant ACLs: $(sdn_vnets "$site" | awk -F: '$4 != "" {print $1 "=" $4}' | tr '\n' ' ')
     platform ACL on: localnetwork/$GUEST_BRIDGE

Check from the workstation: lab/verify/sdn-check.sh $site
NEXT
}

# --- template: AlmaLinux 10 GenericCloud template (ASM-01) -----------------------------
# Picks the image for the host's CPU level (x86-64-v3, else the x86_64_v2 build with CPU
# type x86-64-v2-AES), downloads a dated build from repo.almalinux.org, verifies CHECKSUM
# against its detached signature with the pinned AlmaLinux 10 key, checks the sha256, and
# builds tmpl-almalinux-10 in the cloud-ref-templates pool: q35, virtio-scsi, serial
# console, guest agent, cloud-init drive, no NIC (clones get theirs from OpenTofu).
# An existing template with the same VMID and name is left as it is.

ALMA_BASE="https://repo.almalinux.org/almalinux/10/cloud"
# AlmaLinux OS 10 <packager@almalinux.org>; checked 2026-11-28 against repo.almalinux.org
# and keys.openpgp.org (same fingerprint from both).
ALMA_KEY_URL="https://repo.almalinux.org/almalinux/RPM-GPG-KEY-AlmaLinux-10"
ALMA_KEY_FPR="EE6DB7B98F5BF5EDD9DA0DE5DEE5C11CC2A1E572"
TEMPLATE_NAME="tmpl-almalinux-10"
TEMPLATE_IMAGE="${TEMPLATE_IMAGE:-}"
TEMPLATE_VMID="${TEMPLATE_VMID:-}"
IMAGE_DIR="/root/cloud-ref/images"

cpu_level() { # -> "x86_64 x86-64-v3" or "x86_64_v2 x86-64-v2-AES" (ASM-01)
  if /lib64/ld-linux-x86-64.so.2 --help 2>/dev/null | grep -q 'x86-64-v3 (supported'; then
    echo "x86_64 x86-64-v3"
  elif /lib64/ld-linux-x86-64.so.2 --help 2>/dev/null | grep -q 'x86-64-v2 (supported'; then
    echo "x86_64_v2 x86-64-v2-AES"
  else
    die "host CPU supports neither x86-64-v3 nor x86-64-v2: AlmaLinux 10 will not run"
  fi
}

fetch_verified_image() { # arch -> prints the verified local image path
  local arch=$1 base gh sum
  base="$ALMA_BASE/$arch/images"
  install -d -m 700 "$IMAGE_DIR"
  gh=$(mktemp -d)
  curl -fsSL --max-time 60 -o "$gh/key" "$ALMA_KEY_URL" || die "cannot fetch the AlmaLinux 10 key"
  curl -fsSL --max-time 60 -o "$gh/CHECKSUM" "$base/CHECKSUM" || die "cannot fetch $base/CHECKSUM"
  curl -fsSL --max-time 60 -o "$gh/CHECKSUM.asc" "$base/CHECKSUM.asc" || die "cannot fetch $base/CHECKSUM.asc"
  GNUPGHOME="$gh" gpg --batch --quiet --import "$gh/key" 2>/dev/null
  [[ "$(GNUPGHOME="$gh" gpg --batch --with-colons --list-keys 2>/dev/null | awk -F: '/^fpr/{print $10; exit}')" == "$ALMA_KEY_FPR" ]] \
    || { rm -rf "$gh"; die "the AlmaLinux 10 key does not have the pinned fingerprint $ALMA_KEY_FPR"; }
  GNUPGHOME="$gh" gpg --batch --quiet --status-fd 1 --verify "$gh/CHECKSUM.asc" "$gh/CHECKSUM" 2>/dev/null \
    | grep -q "^\[GNUPG:\] VALIDSIG $ALMA_KEY_FPR" \
    || { rm -rf "$gh"; die "CHECKSUM is not signed by $ALMA_KEY_FPR"; }

  # Newest dated build unless pinned; never "latest", so the template records what it is.
  if [[ -z "$TEMPLATE_IMAGE" ]]; then
    TEMPLATE_IMAGE=$(grep -oE "AlmaLinux-10-GenericCloud-10\.[0-9]+-[0-9]{8}\.[0-9]+\.$arch\.qcow2$" "$gh/CHECKSUM" | sort -V | tail -n 1)
  fi
  [[ "$TEMPLATE_IMAGE" =~ ^AlmaLinux-10-GenericCloud-[A-Za-z0-9._-]+\.qcow2$ ]] \
    || { rm -rf "$gh"; die "no usable image name (got '$TEMPLATE_IMAGE')"; }
  sum=$(awk -v f="$TEMPLATE_IMAGE" '$2 == f {print $1}' "$gh/CHECKSUM")
  rm -rf "$gh"
  [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || die "$TEMPLATE_IMAGE is not listed in the signed CHECKSUM"

  local img="$IMAGE_DIR/$TEMPLATE_IMAGE"
  if [[ -f "$img" ]] && [[ "$(sha256sum "$img" | cut -d' ' -f1)" == "$sum" ]]; then
    log INFO "image already downloaded and verified: $img" >&2
  else
    log INFO "downloading $base/$TEMPLATE_IMAGE" >&2
    curl -fL --retry 3 --max-time 1800 -o "$img.part" "$base/$TEMPLATE_IMAGE" >&2 || die "download failed"
    [[ "$(sha256sum "$img.part" | cut -d' ' -f1)" == "$sum" ]] \
      || { rm -f "$img.part"; die "sha256 mismatch for $TEMPLATE_IMAGE"; }
    mv "$img.part" "$img"
    log OK "downloaded and verified $TEMPLATE_IMAGE (sha256 $sum, signed CHECKSUM)" >&2
  fi
  printf '%s %s\n' "$img" "$sum"
}

stage_template() {
  require_root
  require_pve
  local site arch cpu range
  site=$(site_name)
  case "$site" in
    site-a) TEMPLATE_VMID=${TEMPLATE_VMID:-8190}; range="8100 8199" ;;
    site-b) TEMPLATE_VMID=${TEMPLATE_VMID:-8290}; range="8200 8299" ;;
    *) die "WG_OOB_ADDR must identify the site (10.90.253.1 or .2)" ;;
  esac
  [[ "$TEMPLATE_VMID" =~ ^[0-9]+$ ]] && (( TEMPLATE_VMID >= ${range% *} && TEMPLATE_VMID <= ${range#* } )) \
    || die "TEMPLATE_VMID must be in ${range/ /-} for $site (got '$TEMPLATE_VMID')"
  [[ -n "$VM_STORAGE" ]] || die "VM_STORAGE is required (SITE_*_VM_STORAGE in .env)"
  pvesm status --storage "$VM_STORAGE" >/dev/null 2>&1 || die "storage '$VM_STORAGE' does not exist or is inactive"
  pveum pool list --output-format json | grep -q '"cloud-ref-templates"' || die "pool cloud-ref-templates missing: run the tokens stage first"
  command -v gpg >/dev/null 2>&1 || die "gpg not found"
  read -r arch cpu <<< "$(cpu_level)"
  log INFO "ASM-01: host supports ${cpu%-AES}; using the $arch image, CPU type $cpu"

  if qm config "$TEMPLATE_VMID" >/dev/null 2>&1; then
    qm config "$TEMPLATE_VMID" | grep -qx "name: $TEMPLATE_NAME" && qm config "$TEMPLATE_VMID" | grep -qx 'template: 1' \
      || die "VMID $TEMPLATE_VMID is taken by something other than $TEMPLATE_NAME"
    log INFO "$TEMPLATE_NAME exists as $TEMPLATE_VMID; left as is (destroy it to rebuild)"
  else
    local img sum
    # Command substitution runs in a subshell: its die only ends that, so check the result.
    read -r img sum <<< "$(fetch_verified_image "$arch")"
    [[ -n "${img:-}" && -f "$img" && "${sum:-}" =~ ^[0-9a-f]{64}$ ]] || die "image download or verification failed"
    TEMPLATE_IMAGE=$(basename "$img")
    qm create "$TEMPLATE_VMID" --name "$TEMPLATE_NAME" --pool cloud-ref-templates \
      --ostype l26 --machine q35 --cpu "$cpu" --cores 2 --memory 2048 \
      --scsihw virtio-scsi-single --serial0 socket --vga serial0 --agent enabled=1 \
      --onboot 0 --tablet 0 \
      --description "cloud-ref template (template stage). Source: $ALMA_BASE/$arch/images/$TEMPLATE_IMAGE, sha256 $sum, CHECKSUM signed by $ALMA_KEY_FPR. Built $(date -u +%FT%TZ)."
    qm set "$TEMPLATE_VMID" --scsi0 "$VM_STORAGE:0,import-from=$img,discard=on,iothread=1" >/dev/null
    qm set "$TEMPLATE_VMID" --ide2 "$VM_STORAGE:cloudinit" --boot order=scsi0 >/dev/null
    qm template "$TEMPLATE_VMID"
    log OK "$TEMPLATE_NAME built as $TEMPLATE_VMID from $TEMPLATE_IMAGE"
  fi

  # Actual state
  local cfg
  cfg=$(qm config "$TEMPLATE_VMID")
  grep -qx 'template: 1' <<< "$cfg" || die "$TEMPLATE_VMID is not a template"
  grep -qx "cpu: $cpu" <<< "$cfg" || die "$TEMPLATE_VMID CPU type is not $cpu"
  grep -qE "^scsi0: $VM_STORAGE:" <<< "$cfg" || die "$TEMPLATE_VMID boot disk is not on $VM_STORAGE"
  grep -qE "^ide2: $VM_STORAGE:.*cloudinit" <<< "$cfg" || die "$TEMPLATE_VMID has no cloud-init drive"
  ! grep -qE '^net[0-9]+:' <<< "$cfg" || die "$TEMPLATE_VMID has a NIC; clones must get theirs from OpenTofu"
  pvesh get /pools/cloud-ref-templates --output-format json | grep -q "\"vmid\":$TEMPLATE_VMID" \
    || die "$TEMPLATE_VMID is not in pool cloud-ref-templates"
  cat <<NEXT
[OK] template stage done on $(hostname -s) ($site): $TEMPLATE_NAME = VMID $TEMPLATE_VMID,
     CPU $cpu, disk on $VM_STORAGE, cloud-init drive, pool cloud-ref-templates

Check from the workstation: lab/verify/template-check.sh $site
NEXT
}

# --- host-metrics: hosts and host plane in Prometheus (card hostplane-metrics) ---------------
# The hosts are not on any guest VLAN (F-22) and vmbr91 is routed only to wg-oob (E-01), so each
# host joins its own site's edge gateway as a wg0 peer of its own class (10.90.254.21 Site A,
# .22 Site B): a client-only tunnel wg-metrics whose only AllowedIP is the site's collector.
# Debian's prometheus-node-exporter listens on the tunnel address; the host firewall admits the
# collector only (firewall stage). The edge gateway forwards collector -> :9100 only (counted)
# and drops anything the host sends that is not a reply. On Site B obs-core-b also scrapes pbs-b
# and audit-sink-b through this link: msp_oob forwards wg-metrics -> vmbr91 for :9100 only.
# A textfile adds PVE status: kit unit state, guests, storage use, WireGuard handshake ages.
hm_units() {
  printf '%s\n' pveproxy.service pvedaemon.service pvestatd.service proxmox-firewall.service chrony.service \
    wg-quick@wg-oob.service wg-quick@wg-metrics.service prometheus-node-exporter.service systemd-journal-upload.service
  [[ "$(site_name)" == site-b ]] && printf '%s\n' msp-oob.service apt-cacher-ng.service
  return 0
}

hm_textfile_script() { # units... -> /usr/local/sbin/cloud-ref-host-metrics on stdout
  cat <<'HEAD'
#!/bin/bash
# Managed by bootstrap-pve-host.sh (stage host-metrics). Every minute: PVE status for the node
# exporter's textfile collector (atomic rename). Labels carry storage names and WireGuard
# allowed-ips, never keys.
set -u
d=/var/lib/prometheus/node-exporter
t=$(mktemp "$d/.cloud-ref.XXXXXX")
{
  echo '# TYPE cloud_ref_unit_active gauge'
  echo '# TYPE cloud_ref_unit_failed gauge'
HEAD
  printf '  for u in %s; do\n' "$*"
  cat <<'BODY'
    s=$(systemctl is-active "$u" 2>/dev/null)
    echo "cloud_ref_unit_active{unit=\"$u\"} $([ "$s" = active ] && echo 1 || echo 0)"
    echo "cloud_ref_unit_failed{unit=\"$u\"} $([ "$s" = failed ] && echo 1 || echo 0)"
  done
  echo '# TYPE cloud_ref_pve_info gauge'
  echo "cloud_ref_pve_info{version=\"$(pveversion | sed -n 's#^pve-manager/\([^ ]*\).*#\1#p')\"} 1"
  echo '# TYPE cloud_ref_pve_guests gauge'
  qm list 2>/dev/null | awk 'NR > 1 {n[$3]++} END {for (s in n) printf "cloud_ref_pve_guests{kind=\"qemu\",state=\"%s\"} %d\n", s, n[s]}'
  echo '# TYPE cloud_ref_pve_storage_bytes gauge'
  pvesm status 2>/dev/null | awk 'NR > 1 && $3 == "active" {printf "cloud_ref_pve_storage_bytes{storage=\"%s\",kind=\"total\"} %d\ncloud_ref_pve_storage_bytes{storage=\"%s\",kind=\"used\"} %d\n", $1, $4 * 1024, $1, $5 * 1024}'
  echo '# TYPE cloud_ref_token_expiry_timestamp_seconds gauge'
BODY
  printf '  for u in %s; do\n' "$KIT_TOKEN_USERS"
  cat <<'BODY'
    pveum user token list "$u" --output-format json 2>/dev/null | python3 -c 'import json,sys; [print("cloud_ref_token_expiry_timestamp_seconds{kind=\"pve\",token=\"%s!%s\"} %d" % (sys.argv[1], t["tokenid"], t.get("expire", 0))) for t in json.load(sys.stdin)]' "$u"
  done
  echo '# TYPE cloud_ref_wg_handshake_age_seconds gauge'
  now=$(date +%s)
  for i in wg-oob wg-metrics; do
    wg show "$i" dump 2>/dev/null | awk -v i="$i" -v now="$now" 'NR > 1 {split($4, a, ","); age = ($5 > 0) ? now - $5 : -1; printf "cloud_ref_wg_handshake_age_seconds{iface=\"%s\",peer=\"%s\"} %d\n", i, a[1], age}'
  done
} > "$t"
chmod 0644 "$t"
mv -f "$t" "$d/cloud-ref.prom"
BODY
}

hm_vm_cfg() { # role ip -> script for a host-plane VM (node exporter on its own address + textfile)
  cat <<CFG
set -eu
export DEBIAN_FRONTEND=noninteractive
if ! dpkg-query -W -f='\${Status}' prometheus-node-exporter 2>/dev/null | grep -q 'install ok installed'; then
  # No start before it is bound to this VM's address (Debian starts services on install).
  printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d; chmod 0755 /usr/sbin/policy-rc.d
  apt-get install -y -q --no-install-recommends prometheus-node-exporter >/dev/null || { rm -f /usr/sbin/policy-rc.d; exit 1; }
  rm -f /usr/sbin/policy-rc.d; echo "installed node exporter"
fi
want="ARGS='--web.listen-address=$2:$HM_PORT --collector.textfile.directory=/var/lib/prometheus/node-exporter'"
if [ "\$(cat /etc/default/prometheus-node-exporter 2>/dev/null)" != "\$want" ]; then
  printf '%s\n' "\$want" > /etc/default/prometheus-node-exporter; systemctl restart prometheus-node-exporter; echo "node exporter on $2:$HM_PORT"
fi
install -d -m 0755 /var/lib/prometheus/node-exporter
cat > /usr/local/sbin/cloud-ref-hp-metrics.new <<'SCRIPT'
#!/bin/bash
# Managed by bootstrap-pve-host.sh (stage host-metrics): $1 status for the node exporter's textfile.
set -u
d=/var/lib/prometheus/node-exporter
t=\$(mktemp "\$d/.cloud-ref.XXXXXX")
{
  echo '# TYPE cloud_ref_unit_active gauge'
  for u in $( [ "$1" = pbs-b ] && echo proxmox-backup.service proxmox-backup-proxy.service || echo systemd-journal-remote.socket systemd-journal-remote.service ) prometheus-node-exporter.service systemd-timesyncd.service; do
    echo "cloud_ref_unit_active{unit=\"\$u\"} \$([ "\$(systemctl is-active "\$u")" = active ] && echo 1 || echo 0)"
  done
SCRIPT
if [ "$1" = pbs-b ]; then
  cat >> /usr/local/sbin/cloud-ref-hp-metrics.new <<'SCRIPT'
  echo '# TYPE cloud_ref_pbs_datastore_bytes gauge'
  p=\$(proxmox-backup-manager datastore list --output-format json 2>/dev/null | python3 -c 'import json,sys; print(next((d["path"] for d in json.load(sys.stdin) if d["name"] == "cloud-ref"), ""))')
  [ -n "\$p" ] && df -B1 --output=size,used "\$p" | awk 'NR == 2 {printf "cloud_ref_pbs_datastore_bytes{kind=\"total\"} %d\ncloud_ref_pbs_datastore_bytes{kind=\"used\"} %d\n", \$1, \$2}'
  # Token expiry (card pbs-token-rotation): 0 = never (alert TokenNeverExpires).
  echo '# TYPE cloud_ref_token_expiry_timestamp_seconds gauge'
  for u in cloudref-site-a@pbs cloudref-site-b@pbs; do
    proxmox-backup-manager user list-tokens "\$u" --output-format json 2>/dev/null | python3 -c 'import json,sys; [print("cloud_ref_token_expiry_timestamp_seconds{kind=\"pbs\",token=\"%s\"} %d" % (t["tokenid"], t.get("expire", 0))) for t in json.load(sys.stdin)]'
  done
SCRIPT
else
  cat >> /usr/local/sbin/cloud-ref-hp-metrics.new <<'SCRIPT'
  # Newest write per uploading host: a host whose audit upload stalls shows a growing age.
  echo '# TYPE cloud_ref_audit_last_write_age_seconds gauge'
  now=\$(date +%s)
  for f in /var/log/journal/remote/remote-*.journal; do
    [ -e "\$f" ] || continue
    h=\$(basename "\$f" .journal); h=\${h#remote-}; h=\${h%%@*}
    echo "\$h \$(stat -c %Y "\$f")"
  done | sort -k1,1 -k2,2nr | awk -v now="\$now" '!seen[\$1]++ {printf "cloud_ref_audit_last_write_age_seconds{remote=\"%s\"} %d\n", \$1, now - \$2}'
SCRIPT
fi
cat >> /usr/local/sbin/cloud-ref-hp-metrics.new <<'SCRIPT'
} > "\$t"
chmod 0644 "\$t"
mv -f "\$t" "\$d/cloud-ref.prom"
SCRIPT
chmod 0755 /usr/local/sbin/cloud-ref-hp-metrics.new
cmp -s /usr/local/sbin/cloud-ref-hp-metrics.new /usr/local/sbin/cloud-ref-hp-metrics 2>/dev/null \
  && rm -f /usr/local/sbin/cloud-ref-hp-metrics.new \
  || { mv -f /usr/local/sbin/cloud-ref-hp-metrics.new /usr/local/sbin/cloud-ref-hp-metrics; echo "textfile script"; }
printf '[Unit]\nDescription=cloud-ref: host-plane status for the node exporter\n[Service]\nType=oneshot\nExecStart=/usr/local/sbin/cloud-ref-hp-metrics\n' > /etc/systemd/system/cloud-ref-hp-metrics.service
printf '[Unit]\nDescription=cloud-ref: host-plane status every minute\n[Timer]\nOnBootSec=60\nOnUnitActiveSec=60\n[Install]\nWantedBy=timers.target\n' > /etc/systemd/system/cloud-ref-hp-metrics.timer
systemctl daemon-reload
systemctl enable --now cloud-ref-hp-metrics.timer >/dev/null 2>&1
systemctl start cloud-ref-hp-metrics.service
systemctl enable --now prometheus-node-exporter >/dev/null 2>&1
for i in \$(seq 1 20); do curl -fs "http://$2:$HM_PORT/metrics" | grep -q '^cloud_ref_unit_active' && break; sleep 1; done
echo "exporter=\$(curl -fs "http://$2:$HM_PORT/metrics" | grep -c '^cloud_ref_')"
CFG
}

stage_host_metrics() {
  require_root
  require_pve
  local site addr coll
  site=$(site_name); addr=$(hm_addr); coll=$(hm_collector)
  [[ "$site" == site-a || "$site" == site-b ]] || die "unknown site (WG_OOB_ADDR)"
  valid_key "$EDGE_WG_PUBKEY" || die "EDGE_WG_PUBKEY is missing or not a WireGuard public key (push-stage.sh reads lab/workstation/keys/edge-gw-*.wg0.pub)"
  [[ "$EDGE_WG_ENDPOINT" =~ ^[0-9.]+:[0-9]+$ ]] || die "EDGE_WG_ENDPOINT must be ip:port of the edge gateway's wg0"
  grep -q -- "-i $HM_IF -source $coll -p tcp -dport $HM_PORT" "/etc/pve/nodes/$(hostname -s)/host.fw" 2>/dev/null \
    || log WARN "host.fw has no $HM_IF rule yet: re-run the firewall stage (and firewall-confirm) so the collector can scrape"
  ensure_pkg wireguard-tools curl

  # wg-metrics: client only, key generated here, the gateway its only peer.
  install -d -m 700 "$WG_DIR"
  local key="$WG_DIR/$HM_IF.key" conf="$WG_DIR/$HM_IF.conf" tmp changed=0
  [[ -s "$key" ]] || { (umask 077; wg genkey > "$key"); log OK "generated $key"; }
  tmp=$(mktemp)
  cat > "$tmp" <<CONF
# Managed by bootstrap-pve-host.sh (stage host-metrics). Peer of the site's edge gateway on wg0
# (peer class 10.90.254.2x): the collector is the only AllowedIP, so nothing else is routed here.
[Interface]
Address = $addr/32
PostUp = wg set %i private-key $key

[Peer]
PublicKey = $EDGE_WG_PUBKEY
Endpoint = $EDGE_WG_ENDPOINT
AllowedIPs = $coll/32
PersistentKeepalive = 25
CONF
  if ! cmp -s "$tmp" "$conf" 2>/dev/null; then install -m 600 "$tmp" "$conf"; changed=1; fi
  rm -f "$tmp"
  systemctl enable wg-quick@$HM_IF >/dev/null 2>&1
  if (( changed )) || ! systemctl is-active --quiet wg-quick@$HM_IF; then
    systemctl restart wg-quick@$HM_IF
    log OK "$HM_IF up: $addr -> $EDGE_WG_ENDPOINT, AllowedIPs $coll/32"
  fi
  [[ "$(wg show $HM_IF peers)" == "$EDGE_WG_PUBKEY" ]] || die "$HM_IF does not have exactly the gateway as peer"

  # Node exporter (Debian's package, not the Grafana repo) on the tunnel address only.
  # Debian starts a freshly installed service at once, and node_exporter's default listens on
  # every address (tailscale0 is open on these hosts, ASM-08): block starts during the install
  # (policy-rc.d) and start it only once it is bound to the tunnel address.
  if ! dpkg-query -W -f='${Status}' prometheus-node-exporter 2>/dev/null | grep -q 'install ok installed'; then
    [[ -e /usr/sbin/policy-rc.d ]] && die "/usr/sbin/policy-rc.d exists already: not overriding it"
    printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d; chmod 0755 /usr/sbin/policy-rc.d
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends prometheus-node-exporter >/dev/null \
      || { rm -f /usr/sbin/policy-rc.d; die "installing prometheus-node-exporter failed"; }
    rm -f /usr/sbin/policy-rc.d
    log OK "installed prometheus-node-exporter (not started)"
  fi
  local want="ARGS='--web.listen-address=$addr:$HM_PORT --collector.textfile.directory=/var/lib/prometheus/node-exporter'"
  install -d -m 0755 /etc/systemd/system/prometheus-node-exporter.service.d /var/lib/prometheus/node-exporter
  tmp=$(mktemp)
  printf '# Managed by bootstrap-pve-host.sh (stage host-metrics)\n[Unit]\nAfter=wg-quick@%s.service\nWants=wg-quick@%s.service\n[Service]\nRestart=always\nRestartSec=10\n' "$HM_IF" "$HM_IF" > "$tmp"
  changed=0
  if ! cmp -s "$tmp" /etc/systemd/system/prometheus-node-exporter.service.d/cloud-ref.conf 2>/dev/null; then
    install -m 0644 "$tmp" /etc/systemd/system/prometheus-node-exporter.service.d/cloud-ref.conf; systemctl daemon-reload; changed=1
  fi
  if [[ "$(cat /etc/default/prometheus-node-exporter 2>/dev/null)" != "$want" ]]; then printf '%s\n' "$want" > /etc/default/prometheus-node-exporter; changed=1; fi
  local units; mapfile -t units < <(hm_units)
  hm_textfile_script "${units[@]}" > "$tmp"
  if ! cmp -s "$tmp" /usr/local/sbin/cloud-ref-host-metrics 2>/dev/null; then install -m 0755 "$tmp" /usr/local/sbin/cloud-ref-host-metrics; log OK "textfile script"; fi
  printf '# Managed by bootstrap-pve-host.sh (stage host-metrics)\n[Unit]\nDescription=cloud-ref: PVE status for the node exporter\n[Service]\nType=oneshot\nExecStart=/usr/local/sbin/cloud-ref-host-metrics\n' > "$tmp"
  cmp -s "$tmp" /etc/systemd/system/cloud-ref-host-metrics.service 2>/dev/null || { install -m 0644 "$tmp" /etc/systemd/system/cloud-ref-host-metrics.service; systemctl daemon-reload; }
  printf '# Managed by bootstrap-pve-host.sh (stage host-metrics)\n[Unit]\nDescription=cloud-ref: PVE status every minute\n[Timer]\nOnBootSec=60\nOnUnitActiveSec=60\n[Install]\nWantedBy=timers.target\n' > "$tmp"
  cmp -s "$tmp" /etc/systemd/system/cloud-ref-host-metrics.timer 2>/dev/null || { install -m 0644 "$tmp" /etc/systemd/system/cloud-ref-host-metrics.timer; systemctl daemon-reload; }
  rm -f "$tmp"
  systemctl enable --now cloud-ref-host-metrics.timer >/dev/null 2>&1
  systemctl start cloud-ref-host-metrics.service
  systemctl enable prometheus-node-exporter >/dev/null 2>&1
  if (( changed )) || ! systemctl is-active --quiet prometheus-node-exporter; then systemctl restart prometheus-node-exporter; fi
  # Read the page first: with pipefail, `curl | grep -q` fails whenever grep stops early (SIGPIPE).
  local page=""
  for _ in $(seq 1 20); do page=$(curl -fs "http://$addr:$HM_PORT/metrics" || true); [[ "$page" == *cloud_ref_pve_info* ]] && break; sleep 1; done
  [[ "$page" == *cloud_ref_pve_info* ]] || die "node exporter does not answer on $addr:$HM_PORT"
  [[ "$(ss -Hltn "sport = :$HM_PORT" | awk '{print $4}' | sort -u)" == "$addr:$HM_PORT" ]] || die "node exporter listens elsewhere than $addr:$HM_PORT"
  log OK "node exporter on $addr:$HM_PORT only, PVE textfile every minute"

  if [[ "$site" == site-b ]]; then
    ensure_msp_oob
    [[ "$(sysctl -n net.ipv4.conf.$HM_IF.forwarding)" == 1 ]] || die "forwarding is off on $HM_IF (msp-oob)"
    local vmid name ip mem cores disk extra r
    while IFS=: read -r vmid name ip mem cores disk extra; do
      hp_fw "$vmid" "$ip" "$name"
      r=$(hm_vm_cfg "$name" "$ip" | hp_ssh "$ip") || die "$name: node exporter setup failed"
      [[ "$(printf '%s\n' "$r" | sed -n 's/^exporter=//p')" =~ ^[1-9] ]] || die "$name: exporter has no cloud-ref metrics ($(printf '%s' "$r" | tr '\n' ' '))"
      log OK "$name: node exporter on $ip:$HM_PORT (obs-core-b only: guest firewall + msp_oob)"
    done < <(hp_vms)
  fi

  cat <<NEXT
[OK] host-metrics stage done on $(hostname -s): $HM_IF $addr, node exporter :$HM_PORT for $coll
     public key: $(wg show $HM_IF public-key)
Next (workstation): push-stage.sh stores the key in lab/workstation/keys/; then
  set -a; . ./.env; set +a; ansible-playbook playbooks/bootstrap-edge.yml   (gateway peer)
  ansible-playbook playbooks/edge-gw.yml; ansible-playbook playbooks/obs.yml
NEXT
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

# --- startup: boot order of kit VMs (section 6, F-23) -----------------------------------
# PVE starts on_boot VMs by ascending order, waits `up` seconds after each and shuts down
# in reverse, waiting at most `down` seconds per VM. Setting `startup` needs Sys.Modify on /,
# which OpenTofu's tokens never get (INV-02): OpenTofu tags each VM tier-<name> and sets
# on_boot; this stage owns the order. Only VMs tagged cloud-ref are touched. `up` is a floor,
# not readiness: dependent services retry; lab/verify/startup-check.sh measures the edge
# tier's real ready time against it.
startup_tier() { # tier -> "order up down"
  case "$1" in
    edge)     echo "10 45 60" ;; # edge-gw-*: wg0, DNS, NTP, forward gate
    platform) echo "20 20 60" ;; # ca, repo, obs, pbs
    alloy)    echo "30 10 60" ;; # alloy-gw-*
    tenant)   echo "40 0 60" ;;
    *) return 1 ;;
  esac
}

stage_startup() {
  require_root
  require_pve
  local vmid tags tier spec want have o u d n=0
  for vmid in $(qm list | awk 'NR > 1 {print $1}'); do
    tags=$(qm config "$vmid" | sed -n 's/^tags: //p' | tr ';' ' ')
    [[ " $tags " == *" cloud-ref "* ]] || continue
    tier=$(printf '%s\n' $tags | sed -n 's/^tier-//p' | head -1)
    if [[ -z "$tier" ]]; then
      if qm config "$vmid" | grep -qx 'onboot: 1'; then log WARN "VM $vmid starts on boot but has no tier-<name> tag"; fi
      continue
    fi
    spec=$(startup_tier "$tier") || die "VM $vmid: unknown tier '$tier'"
    read -r o u d <<<"$spec"
    want="order=$o,up=$u,down=$d"
    have=$(qm config "$vmid" | sed -n 's/^startup: //p')
    if [[ "$have" != "$want" ]]; then
      qm set "$vmid" --startup "$want" >/dev/null
      log OK "VM $vmid ($tier): startup $want${have:+ (was $have)}"
    fi
    [[ "$(qm config "$vmid" | sed -n 's/^startup: //p')" == "$want" ]] || die "VM $vmid: startup is not $want after setting it"
    n=$((n + 1))
  done
  log OK "startup set on $n kit VM(s); non-kit VMs untouched"
  qm list | awk 'NR > 1 {print $1}' | while read -r vmid; do
    printf '  %-5s %-22s onboot=%s startup=%s\n' "$vmid" "$(qm config "$vmid" | sed -n 's/^name: //p')" \
      "$(qm config "$vmid" | sed -n 's/^onboot: //p')" "$(qm config "$vmid" | sed -n 's/^startup: //p')"
  done
}

case "${1:-}" in
  wg-oob) stage_wg_oob ;;
  firewall) stage_firewall ;;
  firewall-confirm) stage_firewall_confirm ;;
  tokens) stage_tokens ;;
  sdn) stage_sdn ;;
  template) stage_template ;;
  startup) stage_startup ;;
  rotate-tokens) stage_rotate_tokens ;;
  host-plane) stage_host_plane ;;
  audit-upload) stage_audit_upload ;;
  pbs-tenants) stage_pbs_tenants ;;
  pbs-storage) stage_pbs_storage ;;
  host-metrics) stage_host_metrics ;;
  pbs-rotate) stage_pbs_rotate ;;
  pbs-operator) stage_pbs_operator ;;
  status) stage_status ;;
  -h|--help) usage ;;
  *) usage >&2; exit 2 ;;
esac
