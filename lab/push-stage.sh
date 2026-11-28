#!/usr/bin/env bash
# push-stage.sh: run a bootstrap stage on a PVE host from the operator workstation.
#
#   lab/push-stage.sh site-a wg-oob
#   lab/push-stage.sh site-b status
#
# Reads SITE_A_SSH, SITE_B_SSH and OPERATOR_WG_PUBKEY from .env at the repo root.
# Copies bootstrap-pve-host.sh to ~/cloud-ref/ on the host over the existing SSH path
# (Tailscale today) and runs it as root: directly for root, through sudo otherwise.
# Written for bash 3.2 so it runs on stock macOS.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)

usage() { echo "usage: $0 site-a|site-b wg-oob|status" >&2; exit 2; }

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
  site-a) target=${SITE_A_SSH:-}; var=SITE_A_SSH; oob_ip=10.90.253.1 ;;
  site-b) target=${SITE_B_SSH:-}; var=SITE_B_SSH; oob_ip=10.90.253.2 ;;
  *) usage ;;
esac
case "$stage" in
  wg-oob|status) ;;
  *) usage ;;
esac
if [ -z "$target" ]; then
  echo "set $var in .env (user@host reachable over SSH)" >&2
  exit 1
fi

vars="WG_OOB_ADDR=$oob_ip/24"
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
