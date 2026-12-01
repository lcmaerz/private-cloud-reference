#!/usr/bin/env bash
# edge-day0.sh: run bootstrap-edge.yml over the temporary Day-0 SSH path.
#
#   lab/edge-day0.sh site-a|site-b          Day-0: connect to the WAN address, keep the Day-0 rule
#   lab/edge-day0.sh site-a|site-b --close  over wg0: re-run without the Day-0 rule (closes it)
#
# Day-0 SSH source: Site A from the operator's public IP (OPERATOR_PUBLIC_IP), Site B from
# the workstation on the Site B LAN (OPERATOR_LAN_IP; edge-gw-b's WAN is on that LAN).
# Needs the Day-0 SSH allow on the hypervisor firewall first:
#   tofu/run.sh apply -var power_on=true -var edge_day0_ssh=true     (site-a)
#   tofu/run.sh apply -var power_on=true -var edge_b_day0_ssh=true   (site-b)
# and, for --close, the wg0 peer active on the workstation (render-wg-oob.sh).
# Written for bash 3.2 (stock macOS).
set -eu

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)
case "${1:-}" in
  site-a) host=edge-gw-a; addr_var=SITE_A_EDGE_WAN_ADDR; src_var=OPERATOR_PUBLIC_IP ;;
  site-b) host=edge-gw-b; addr_var=SITE_B_EDGE_WAN_ADDR; src_var=OPERATOR_LAN_IP ;;
  *) echo "usage: $0 site-a|site-b [--close]" >&2; exit 2 ;;
esac
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
cd "$repo" || exit 1
if [ "${2:-}" = "--close" ]; then
  # Over wg0 (inventory address), without DAY0_SSH_SOURCE: the eth0 SSH rule disappears.
  DAY0_SSH_SOURCE="" exec ansible-playbook playbooks/bootstrap-edge.yml -l "$host"
fi
eval "wan=\${$addr_var:-}"
[ -n "$wan" ] || { echo "set $addr_var in .env" >&2; exit 1; }
eval "src=\${$src_var:-}"
[ -n "$src" ] || { echo "set $src_var in .env" >&2; exit 1; }
# The inventory binds SSH to the wg0 source address; the Day-0 path is the WAN, so drop it.
DAY0_SSH_SOURCE=$src exec ansible-playbook playbooks/bootstrap-edge.yml \
  -l "$host" -e "ansible_host=${wan%/*}" -e "ansible_ssh_common_args=''"
