#!/usr/bin/env bash
# edge-day0-check.sh: active check after edge-bootstrap (Day-0 closed, wg0 is the path in).
#
#   lab/verify/edge-day0-check.sh site-a
#
# From the workstation: SSH to the WAN address is closed; SSH over wg0 (bound to
# 10.90.254.10) works. On the gateway, over wg0: forwarding off unless the forward gate is
# active, rp_filter strict, IPv6
# forwarding off, wg0 listening with the operator peer, msp-edge loaded with no SSH rule
# on the WAN interface. On the host: the WAN NIC's hypervisor firewall admits only wg0.
# Writes evidence/edge-day0-<site>-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
case "${1:-}" in
  site-a) wg0=10.90.254.1; vmid=8101; addr_var=SITE_A_EDGE_WAN_ADDR; ssh_var=SITE_A_SSH ;;
  *) echo "usage: $0 site-a" >&2; exit 2 ;;
esac
site=$1
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
eval "wan=\${$addr_var:-}"; wan=${wan%/*}
eval "host=\${$ssh_var:-}"
sudo="sudo -n "
[ "${host%@*}" = "root" ] && sudo=""

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$repo/evidence"
out="$repo/evidence/edge-day0-$site-$stamp.json"
json_escape() { printf '%s' "$1" | tr -d '\r' | tr '\n' ' ' | sed 's/\\/\\\\/g; s/"/\\"/g'; }
checks=""
all_pass=true
record() { # name expected actual
  pass=false
  [ "$2" = "$3" ] && pass=true
  [ -n "$checks" ] && checks="$checks,"
  checks="$checks{\"name\":\"$1\",\"expected\":\"$(json_escape "$2")\",\"actual\":\"$(json_escape "$3")\",\"pass\":$pass}"
  if [ "$pass" = true ]; then printf '  PASS  %s\n' "$1"; else printf '  FAIL  %s (expected %s, got %s)\n' "$1" "$2" "$3"; all_pass=false; fi
}

echo "==> edge Day-0 check for $site"
record wan.ssh_closed closed "$(nc -G 5 -w 5 -z "$wan" 22 >/dev/null 2>&1 && echo open || echo closed)"

g=$(ssh -o BatchMode=yes -o ConnectTimeout=10 -b 10.90.254.10 "ops@$wg0" 'sudo -n bash -s' 2>/dev/null <<'EOF'
echo "reached=yes"
echo "ip_forward=$(sysctl -n net.ipv4.ip_forward)"
echo "gate=$(systemctl is-active cloud-ref-forward-gate 2>/dev/null || true)"
echo "rp_filter=$(sysctl -n net.ipv4.conf.all.rp_filter)"
echo "ipv6_forwarding=$(sysctl -n net.ipv6.conf.all.forwarding)"
echo "wg0_port=$(wg show wg0 listen-port 2>/dev/null)"
echo "wg0_operator_peer=$(wg show wg0 allowed-ips 2>/dev/null | grep -c '10.90.254.10/32')"
echo "msp_edge=$(nft list table inet msp-edge >/dev/null 2>&1 && echo loaded || echo missing)"
echo "wan_ssh_rules=$(nft list chain inet msp-edge input 2>/dev/null | grep -c 'iifname "eth0".*dport 22')"
echo "input_policy=$(nft list chain inet msp-edge input 2>/dev/null | sed -n 's/.*policy \([a-z]*\);.*/\1/p')"
echo "forward_policy=$(nft list chain inet msp-edge forward 2>/dev/null | sed -n 's/.*policy \([a-z]*\);.*/\1/p')"
EOF
)
val() { printf '%s\n' "$g" | sed -n "s/^$1=//p"; }
record wg0.ssh_reachable yes "$(val reached)"
# Forwarding is on exactly while the forward gate (edge-gw.yml) is active.
want_fwd=0
[ "$(val gate)" = active ] && want_fwd=1
record gw.ip_forward "$want_fwd" "$(val ip_forward)"
record gw.rp_filter 1 "$(val rp_filter)"
record gw.ipv6_forwarding 0 "$(val ipv6_forwarding)"
record gw.wg0_listen_port 51820 "$(val wg0_port)"
record gw.wg0_operator_peer 1 "$(val wg0_operator_peer)"
record gw.msp_edge_table loaded "$(val msp_edge)"
record gw.no_wan_ssh_rule 0 "$(val wan_ssh_rules)"
record gw.input_policy drop "$(val input_policy)"
record gw.forward_policy drop "$(val forward_policy)"

rules=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" "${sudo}sed -n '/^\[RULES\]/,\$p' /etc/pve/firewall/$vmid.fw" 2>/dev/null | grep -E '^(IN|OUT) ' | sed 's/ #.*//')
record hv.wan_rules "IN ACCEPT -i net0 -p udp -dport 51820" "$rules"

printf '{"test":"edge-day0","site":"%s","timestamp":"%s","checks":[%s],"pass":%s}\n' "$site" "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
