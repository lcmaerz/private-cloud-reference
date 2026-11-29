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

usage() { echo "usage: $0 site-a|site-b wg-oob|firewall|firewall-confirm|tokens|sdn|template|startup|rotate-tokens|status" >&2; exit 2; }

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
  wg-oob|status|firewall|firewall-confirm|tokens|sdn|template|startup|rotate-tokens) ;;
  *) usage ;;
esac
if [ -z "$target" ]; then
  echo "set $var in .env (user@host reachable over SSH)" >&2
  exit 1
fi

vars="WG_OOB_ADDR=$oob_ip/24 WG_OOB_PORT=$port"
for v in WAN_IF FW_ROLLBACK_SECS FW_TAILSCALE_TEMP VM_STORAGE PROBE_VMID TOKEN_DAYS TEMPLATE_VMID TEMPLATE_IMAGE ROTATE_WITHIN_DAYS ROTATE_FORCE; do
  eval "val=\${$v:-}"
  [ -n "$val" ] && vars="$vars $v=$(printf '%q' "$val")"
done
if [ "$stage" = "wg-oob" ]; then
  if [ -z "${OPERATOR_WG_PUBKEY:-}" ]; then
    echo "set OPERATOR_WG_PUBKEY in .env (the workstation's wg-oob public key)" >&2
    exit 1
  fi
  vars="$vars OPERATOR_WG_PUBKEY=$(printf '%q' "$OPERATOR_WG_PUBKEY")"
fi

echo "==> $site ($target): $stage"
ssh "$target" 'mkdir -p ~/cloud-ref && chmod 700 ~/cloud-ref'
scp -q "$here/bootstrap-pve-host.sh" "$target:cloud-ref/bootstrap-pve-host.sh"
# -t so sudo can ask for a password.
ssh -t "$target" "chmod 700 ~/cloud-ref/bootstrap-pve-host.sh && \
  if [ \"\$(id -u)\" -eq 0 ]; then env $vars ~/cloud-ref/bootstrap-pve-host.sh $stage; \
  else sudo env $vars ~/cloud-ref/bootstrap-pve-host.sh $stage; fi"
