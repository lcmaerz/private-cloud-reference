#!/usr/bin/env bash
# edge-day0-check.sh: active check after edge-bootstrap (Day-0 closed, wg0 is the path in).
#
#   lab/verify/edge-day0-check.sh site-a|site-b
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
  site-a) wg0=10.90.254.1; vmid=8101; addr_var=SITE_A_EDGE_WAN_ADDR; ssh_var=SITE_A_SSH; port_var=SITE_A_WG0_PORT ;;
  site-b) wg0=10.90.254.2; vmid=8201; addr_var=SITE_B_EDGE_WAN_ADDR; ssh_var=SITE_B_SSH; port_var=SITE_B_WG0_PORT ;;
  *) echo "usage: $0 site-a|site-b" >&2; exit 2 ;;
esac
site=$1
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
wan=${!addr_var:-}; wan=${wan%/*}
port=${!port_var:-51820}
host=${!ssh_var:-}
sudo="sudo -n "
[ "${host%@*}" = "root" ] && sudo=""

tmpf=$(mktemp); trap 'rm -f "$tmpf"' EXIT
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
record gw.wg0_listen_port "$port" "$(val wg0_port)"
record gw.wg0_operator_peer 1 "$(val wg0_operator_peer)"
record gw.msp_edge_table loaded "$(val msp_edge)"
record gw.no_wan_ssh_rule 0 "$(val wan_ssh_rules)"
record gw.input_policy drop "$(val input_policy)"
record gw.forward_policy drop "$(val forward_policy)"

rules=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" "${sudo}sed -n '/^\[RULES\]/,\$p' /etc/pve/firewall/$vmid.fw" 2>/dev/null | grep -E '^(IN|OUT) ' | sed 's/ #.*//')
# wg0, plus public HTTPS while the site's ingress is open (dmz-ingress, SITE_*_INGRESS_OPEN).
open_var=SITE_A_INGRESS_OPEN; [ "$site" = site-b ] && open_var=SITE_B_INGRESS_OPEN
ing=${!open_var:-0}
want_in="IN ACCEPT -i net0 -p udp -dport $port"
[ "$ing" = 1 ] && want_in="$want_in
IN ACCEPT -i net0 -p tcp -dport 443"
record hv.wan_rules_in "$want_in" "$(printf '%s\n' "$rules" | grep '^IN ')"

if [ "$site" = site-b ]; then
  # edge-gw-b's WAN is the operator's LAN: outbound it may reach only the router there.
  gw_lan=${SITE_B_EDGE_WAN_GW:-}
  record hv.wan_rules_out "OUT ACCEPT -i net0 -dest $gw_lan|OUT DROP -i net0 -dest 10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,100.64.0.0/10" \
    "$(printf '%s\n' "$rules" | grep '^OUT ' | tr '\n' '|' | sed 's/|$//')"
  # Active: edge-gw-b tries the workstation and the PVE host on the LAN; the host counts
  # frames from edge-gw-b's address on its physical uplink port. Control: the router.
  lan_host=$(ssh -o BatchMode=yes "$host" "ip -4 -o addr show dev vmbr0 | awk '{print \$4}' | cut -d/ -f1")
  ssh -o BatchMode=yes "$host" "${sudo}python3 -I - $wan $gw_lan 25" > "$tmpf" 2>&1 <<'PY2' &
import os, socket, sys, time
src, gw, secs = socket.inet_aton(sys.argv[1]), socket.inet_aton(sys.argv[2]), int(sys.argv[3])
socks = []
for p in os.listdir("/sys/class/net/vmbr0/brif"):
    if p.startswith(("tap", "fw", "veth")): continue
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.ntohs(3)); s.bind((p, 0)); s.setblocking(False); socks.append(s)
to_gw = to_lan = 0; end = time.time() + secs
while time.time() < end:
    for s in socks:
        try:
            while True:
                f = s.recv(4096)
                if f[12:14] != b"\x08\x00" or f[26:30] != src: continue
                d = f[30:34]
                if d == gw: to_gw += 1
                elif d[:3] == src[:3]: to_lan += 1
        except BlockingIOError:
            pass
    time.sleep(0.02)
print("to_gw=%d" % to_gw); print("to_lan=%d" % to_lan)
PY2
  sn=$!
  sleep 3
  # shellcheck disable=SC2087 # expanded here on purpose; the escaped \$ parts run on the gateway
  a=$(ssh -o BatchMode=yes -o ConnectTimeout=10 -b 10.90.254.10 "ops@$wg0" 'bash -s' 2>/dev/null <<EOF
echo gw_ping=\$(ping -c2 -W2 $gw_lan >/dev/null 2>&1 && echo answers || echo silent)
echo ws=\$(ping -c2 -W2 ${OPERATOR_LAN_IP:-192.0.2.1} >/dev/null 2>&1 && echo answers || echo silent)
echo pve=\$(timeout 4 bash -c "</dev/tcp/$lan_host/22" 2>/dev/null && echo open || echo blocked)
echo internet=\$(curl -s -m6 -o /dev/null https://1.1.1.1 && echo yes || echo no)
EOF
)
  wait "$sn"
  v() { printf '%s\n' "$1" | sed -n "s/^$2=//p"; }
  record lan.router_reachable answers "$(v "$a" gw_ping)"
  record lan.workstation_unreachable silent "$(v "$a" ws)"
  record lan.pve_host_unreachable blocked "$(v "$a" pve)"
  record lan.internet_reachable yes "$(v "$a" internet)"
  record lan.control_frames_to_router_seen yes "$([ "$(v "$(cat "$tmpf")" to_gw)" -gt 0 ] 2>/dev/null && echo yes || echo no)"
  record lan.no_frames_to_other_lan_hosts 0 "$(v "$(cat "$tmpf")" to_lan)"
fi

printf '{"test":"edge-day0","site":"%s","timestamp":"%s","checks":[%s],"pass":%s}\n' "$site" "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
