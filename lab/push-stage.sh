#!/usr/bin/env bash
# push-stage.sh: run a bootstrap stage on a PVE host from the operator workstation.
#
#   lab/push-stage.sh site-a wg-oob
#   lab/push-stage.sh site-b status
#
# Reads SITE_A_SSH, SITE_B_SSH, OPERATOR_WG_PUBKEY and the optional
# SITE_A_WG_OOB_PORT / SITE_B_WG_OOB_PORT (default 51821) from .env at the repo root.
# Copies bootstrap-pve-host.sh to ~/cloud-ref/ on the host over the existing SSH path
# (Tailscale today) and runs it as root: directly for root, through sudo otherwise.
# Written for bash 3.2 so it runs on stock macOS.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)

usage() { echo "usage: $0 site-a|site-b wg-oob|firewall|firewall-confirm|tokens|sdn|template|startup|rotate-tokens|host-plane|audit-upload|pbs-tenants|host-metrics|pbs-rotate|pbs-operator|status" >&2; exit 2; }

[ $# -eq 2 ] || usage
site=$1
stage=$2

if [ ! -f "$repo/.env" ]; then
  echo "missing $repo/.env: copy .env.example and fill it in" >&2
  exit 1
fi
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a

# shellcheck disable=SC2034 # VM_STORAGE and PROBE_VMID are passed on by name (loop below)
case "$site" in
  site-a) target=${SITE_A_SSH:-}; var=SITE_A_SSH; oob_ip=10.90.253.1
          port=${SITE_A_WG_OOB_PORT:-51821}; port_var=SITE_A_WG_OOB_PORT
          VM_STORAGE=${SITE_A_VM_STORAGE:-}; PROBE_VMID=${SITE_A_PROBE_VMID:-} ;;
  site-b) target=${SITE_B_SSH:-}; var=SITE_B_SSH; oob_ip=10.90.253.2
          port=${SITE_B_WG_OOB_PORT:-51821}; port_var=SITE_B_WG_OOB_PORT
          VM_STORAGE=${SITE_B_VM_STORAGE:-}; PROBE_VMID=${SITE_B_PROBE_VMID:-} ;;
  *) usage ;;
esac
case "$port" in
  ''|*[!0-9]*) echo "$port_var must be a number (got '$port')" >&2; exit 1 ;;
esac
if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
  echo "$port_var must be 1-65535 (got $port)" >&2
  exit 1
fi
case "$stage" in
  wg-oob|status|firewall|firewall-confirm|tokens|sdn|template|startup|rotate-tokens|host-plane|audit-upload|pbs-tenants|host-metrics|pbs-rotate|pbs-operator) ;;
  *) usage ;;
esac
if [ -z "$target" ]; then
  echo "set $var in .env (user@host reachable over SSH)" >&2
  exit 1
fi

vars="WG_OOB_ADDR=$oob_ip/24 WG_OOB_PORT=$port"
for v in WAN_IF FW_ROLLBACK_SECS FW_TAILSCALE_TEMP VM_STORAGE PROBE_VMID TOKEN_DAYS TEMPLATE_VMID TEMPLATE_IMAGE ROTATE_WITHIN_DAYS ROTATE_FORCE HP_DATASTORE_GB PBS_OPERATOR_RESET; do
  eval "val=\${$v:-}"
  [ -n "$val" ] && vars="$vars $v=$(printf '%q' "$val")"
done
if [ "$stage" = "wg-oob" ]; then
  if [ -z "${OPERATOR_WG_PUBKEY:-}" ]; then
    echo "set OPERATOR_WG_PUBKEY in .env (the workstation's wg-oob public key)" >&2
    exit 1
  fi
  vars="$vars OPERATOR_WG_PUBKEY=$(printf '%q' "$OPERATOR_WG_PUBKEY")"
  # E-01: the other host as a peer, for the Site B host plane only. Site A reaches pbs-b
  # and audit-sink-b through it; Site B sees only pve-site-a. Skipped while the other host
  # has no wg-oob yet.
  case "$site" in
    site-a) o_target=${SITE_B_SSH:-}; o_ep=${SITE_B_WG_ENDPOINT:-}; o_allowed="10.90.252.20/32,10.90.252.21/32" ;;
    *) o_target=${SITE_A_SSH:-}; o_ep=${SITE_A_WG_ENDPOINT:-}; o_allowed="10.90.253.1/32" ;;
  esac
  o_sudo="sudo -n "; [ "${o_target%@*}" = root ] && o_sudo=""
  o_pub=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$o_target" "${o_sudo}wg show wg-oob public-key" 2>/dev/null || true)
  if [ -n "$o_pub" ] && [ -n "$o_ep" ]; then
    vars="$vars SITE_PEER_PUBKEY=$(printf '%q' "$o_pub") SITE_PEER_ENDPOINT=$(printf '%q' "$o_ep") SITE_PEER_ALLOWED=$o_allowed"
  else
    echo "note: no wg-oob key from the other host; the E-01 host peer is left out" >&2
  fi
fi

if [ "$stage" = "host-metrics" ]; then
  # The site's edge gateway: its wg0 key (from bootstrap-edge.yml) and its WAN address + wg0 port.
  case "$site" in
    site-a) gw=edge-gw-a; gw_addr=${SITE_A_EDGE_WAN_ADDR:-}; gw_port=${SITE_A_WG0_PORT:-51820} ;;
    *) gw=edge-gw-b; gw_addr=${SITE_B_EDGE_WAN_ADDR:-}; gw_port=${SITE_B_WG0_PORT:-51820} ;;
  esac
  kf="$repo/lab/workstation/keys/$gw.wg0.pub"
  if [ ! -s "$kf" ] || [ -z "$gw_addr" ]; then
    echo "need $kf (bootstrap-edge.yml) and the gateway's WAN address in .env" >&2
    exit 1
  fi
  vars="$vars EDGE_WG_PUBKEY=$(printf '%q' "$(cat "$kf")") EDGE_WG_ENDPOINT=$(printf '%q' "${gw_addr%/*}:$gw_port")"
fi

echo "==> $site ($target): $stage"
ssh "$target" 'mkdir -p ~/cloud-ref && chmod 700 ~/cloud-ref'
scp -q "$here/bootstrap-pve-host.sh" "$target:cloud-ref/bootstrap-pve-host.sh"
# -t so sudo can ask for a password.
ssh -t "$target" "chmod 700 ~/cloud-ref/bootstrap-pve-host.sh && \
  if [ \"\$(id -u)\" -eq 0 ]; then env $vars ~/cloud-ref/bootstrap-pve-host.sh $stage; \
  else sudo env $vars ~/cloud-ref/bootstrap-pve-host.sh $stage; fi"

if [ "$stage" = "host-metrics" ]; then
  # The host's wg-metrics public key, for bootstrap-edge.yml (gitignored, public keys only).
  sudo_p="sudo -n "; [ "${target%@*}" = root ] && sudo_p=""
  pub=$(ssh -o BatchMode=yes "$target" "${sudo_p}wg show wg-metrics public-key" 2>/dev/null || true)
  case "$pub" in
    *=) printf '%s\n' "$pub" > "$repo/lab/workstation/keys/pve-$site.wg-metrics.pub"
        echo "==> stored lab/workstation/keys/pve-$site.wg-metrics.pub" ;;
    *) echo "could not read the host's wg-metrics key" >&2; exit 1 ;;
  esac
fi
