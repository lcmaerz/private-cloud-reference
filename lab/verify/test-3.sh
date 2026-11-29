#!/usr/bin/env bash
# test-3.sh: Test 3, host firewall coexistence (RFC-001 section 8, E-01 firewall split).
#
#   lab/verify/test-3.sh site-a|site-b
#
#   1  operator path: :8006 = 200 and SSH over wg-oob
#   2  outside path: :8006, :22 (and Site A's :2223) closed from a non-operator source
#        site-a: from edge-gw-a's WAN address     site-b: from the operator's LAN
#   3  spoofed operator source: a temporary netns on the host (veth, 192.0.2.0/30) sends a SYN
#      to :8006 from 10.90.253.10; no SYN-ACK may leave the host (counted on wg-oob)
#   4  msp_oob coexistence: the RFC's msp_oob table is loaded temporarily, proxmox-firewall is
#      restarted, both must still be there and steps 1-3 must still hold; then it is removed
#   5  vmbr0 not forwarding; nftables.service can't flush proxmox-firewall
#   6  br_netfilter recorded; guests on vmbr0 still reachable with msp_oob loaded
#   7  pve-site-a -> pbs-b through msp_oob: lab/verify/hostplane-check.sh (test3.step7.*)
# Writes evidence/test-3-<site>-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
case "${1:-}" in
  site-a) host_ip=10.90.253.1; ssh_var=SITE_A_SSH; ep_var=SITE_A_WG_ENDPOINT ;;
  site-b) host_ip=10.90.253.2; ssh_var=SITE_B_SSH; ep_var=SITE_B_WG_ENDPOINT ;;
  *) echo "usage: $0 site-a|site-b" >&2; exit 2 ;;
esac
site=$1
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
cd "$repo"
eval "target=\${$ssh_var:-}"
eval "ep=\${$ep_var:-}"
sudo="sudo -n "
[ "${target%@*}" = "root" ] && sudo=""
hsh() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" "${sudo}bash -s -- $*"; }

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/test-3-$site-$stamp.json"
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
val() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1; }

step1() { # prefix
  c=$(curl -sk --max-time 6 -o /dev/null -w '%{http_code}' "https://$host_ip:8006/")
  record "$1.operator_api_8006" 200 "$c"
  s=$(ssh -o BatchMode=yes -o ConnectTimeout=6 "${target%@*}@$host_ip" true >/dev/null 2>&1 && echo ok || echo fail)
  record "$1.operator_ssh_22" ok "$s"
}
step2() { # prefix
  if [ "$site" = site-a ]; then
    r=$(ssh -o BatchMode=yes -o ConnectTimeout=8 -b 10.90.254.10 ops@10.90.254.1 \
      "for p in 8006 22 2223; do timeout 4 bash -c \"</dev/tcp/${ep%:*}/\$p\" 2>/dev/null && echo p\$p=open || echo p\$p=closed; done" 2>/dev/null)
    for p in 8006 22 2223; do record "$1.from_edge_wan.port_$p" closed "$(val "$r" "p$p")"; done
  else
    lan=$(echo 'ip -4 -o addr show dev vmbr0 | awk "{print \$4}" | cut -d/ -f1' | hsh)
    for p in 8006 22 3128; do
      record "$1.from_operator_lan.port_$p" closed "$(nc -G 4 -w 4 -z "$lan" "$p" >/dev/null 2>&1 && echo open || echo closed)"
    done
  fi
}
step3() { # prefix
  # Control: a real connection from the workstation during the capture window.
  ctl_port=$((46000 + RANDOM % 2000)) # fresh each run: a reused port may still be in TIME_WAIT
  ( sleep 4; curl -sk -m 5 --local-port "$ctl_port" -o /dev/null "https://$host_ip:8006/" ) &
  ctl=$!
  r=$(hsh "$ctl_port" <<'EOF'
set -u
ctl_port=$1
ip netns del cloudref-t3 2>/dev/null; ip link del cr-t3h 2>/dev/null
ip netns add cloudref-t3
ip link add cr-t3h type veth peer name cr-t3n netns cloudref-t3
ip addr add 192.0.2.1/30 dev cr-t3h; ip link set cr-t3h up
ip -n cloudref-t3 link set lo up; ip -n cloudref-t3 link set cr-t3n up
ip -n cloudref-t3 addr add 192.0.2.2/30 dev cr-t3n
ip -n cloudref-t3 addr add 10.90.253.10/32 dev cr-t3n
ip -n cloudref-t3 route add default via 192.0.2.1
# Captures: SYN-ACKs to 10.90.253.10 on wg-oob (45678 = spoofed SYN, ctl_port = control
# connection from the real workstation), and the spoofed SYN arriving on the veth.
# ETH_P_ALL, not ETH_P_IP: on the WireGuard interface an ETH_P_IP socket sees only incoming
# packets, so it would miss exactly the SYN-ACK this step looks for.
python3 - "$ctl_port" <<'PY' &
import select, socket, struct, sys, time
ctl = int(sys.argv[1])
def mk(i):
    s = socket.socket(socket.AF_PACKET, socket.SOCK_DGRAM, socket.ntohs(0x0003)); s.bind((i, 0)); return s
wg, veth = mk("wg-oob"), mk("cr-t3h")
op = socket.inet_aton("10.90.253.10")
end = time.time() + 14; synack = {45678: 0, ctl: 0}; syn_in = 0
while time.time() < end:
    r, _, _ = select.select([wg, veth], [], [], 0.5)
    for s in r:
        p = s.recv(4096)
        if len(p) < 40 or p[0] >> 4 != 4 or p[9] != 6: continue
        ihl = (p[0] & 15) * 4
        sp, dp = struct.unpack("!HH", p[ihl:ihl+4]); flags = p[ihl+13]
        if s is wg and p[16:20] == op and sp == 8006 and dp in synack and flags & 0x12 == 0x12: synack[dp] += 1
        if s is veth and p[12:16] == op and dp == 8006 and flags & 0x02: syn_in += 1
print("synack_on_wg_oob=%d" % synack[45678])
print("control_synack_on_wg_oob=%d" % synack[ctl])
print("spoofed_syn_arrived=%d" % syn_in)
PY
sleep 1
ip netns exec cloudref-t3 curl -sk -m 5 --interface 10.90.253.10 --local-port 45678 -o /dev/null https://192.0.2.1:8006/ ; echo "spoof_curl_rc=$?"
wait
echo "rp_filter_all=$(sysctl -n net.ipv4.conf.all.rp_filter) rp_filter_veth=$(sysctl -n net.ipv4.conf.cr-t3h.rp_filter)"
ip netns del cloudref-t3; ip link del cr-t3h 2>/dev/null
echo "cleaned=$( { ip netns list; ip -o link show; } | grep -cE 'cloudref-t3|cr-t3h')"
EOF
)
  wait "$ctl" 2>/dev/null
  record "$1.spoofed_operator.syn_reached_host" yes "$([ "$(val "$r" spoofed_syn_arrived)" -gt 0 ] 2>/dev/null && echo yes || echo no)"
  record "$1.spoofed_operator.capture_sees_control_synack" yes "$([ "$(val "$r" control_synack_on_wg_oob)" -gt 0 ] 2>/dev/null && echo yes || echo no)"
  record "$1.spoofed_operator.no_synack_leaves_host" 0 "$(val "$r" synack_on_wg_oob)"
  record "$1.spoofed_operator.netns_removed" 0 "$(val "$r" cleaned)"
  spoof_detail=$(printf '%s\n' "$r" | grep -E '^rp_filter' | head -1)
}

msp_oob_load() { # as in RFC-001 section 5; inert unless wg-oob <-> vmbr91 traffic exists
  hsh <<'EOF'
cat > /root/cloud-ref/msp_oob-t3.nft <<'NFT'
table inet msp_oob {}
delete table inet msp_oob
table inet msp_oob {
    chain forward {
        type filter hook forward priority filter + 10; policy accept;
        iifname != { "wg-oob", "vmbr91" } oifname != { "wg-oob", "vmbr91" } accept
        ct state established,related accept
        ct state invalid drop
        iifname "wg-oob" ip saddr 10.90.253.1  ip daddr 10.90.252.20 tcp dport 8007  accept
        iifname "wg-oob" ip saddr 10.90.253.1  ip daddr 10.90.252.21 tcp dport 19532 accept
        iifname "wg-oob" ip saddr 10.90.253.10 ip daddr 10.90.252.20 tcp dport 8007  accept
        counter log prefix "msp_oob drop: " drop
    }
}
NFT
mkdir -p /root/cloud-ref; nft -f /root/cloud-ref/msp_oob-t3.nft && echo loaded=yes
EOF
}
tables() { echo 'echo tables=$(nft list tables | awk "{print \$2\"/\"\$3}" | sort | tr "\n" " ")' | hsh; }

# Non-kit guests running on vmbr0, by their NIC MACs (no addresses or MACs in Git): how
# many answer on a common TCP port from the workstation. Compared before/with msp_oob.
guest_reach() {
  macs=$(hsh <<'EOF'
for v in $(qm list | awk 'NR>1 && $3=="running" && ($1<8100 || $1>8299) {print $1}'); do
  qm config "$v" | sed -n 's/^net[0-9]*: [a-z0-9]*=\([0-9A-Fa-f:]*\),bridge=vmbr0.*/\1/p'
done
EOF
)
  n=0; total=0
  for mac in $macs; do
    total=$((total + 1))
    m=$(echo "$mac" | tr A-F a-f)
    ipa=$(echo "ip -4 neigh show dev vmbr0 | grep -i ' $m ' | awk '{print \$1}' | head -1" | hsh)
    if [ -z "$ipa" ]; then
      ms=$(echo "$m" | sed -E 's/(^|:)0([0-9a-f])/\1\2/g')
      ipa=$(arp -an | grep -i " at $ms " | sed -E 's/.*\(([0-9.]+)\).*/\1/' | head -1)
    fi
    [ -n "$ipa" ] || continue
    for port in 22 25 80 443; do
      nc -G 3 -w 3 -z "$ipa" "$port" >/dev/null 2>&1 && { n=$((n + 1)); break; }
    done
  done
  echo "$n/$total"
}

echo "==> Test 3 for $site ($host_ip)"
step1 step1
step2 step2
step3 step3
g0=$(guest_reach)
[ -n "${spoof_detail:-}" ] && echo "        $spoof_detail"

# 4. msp_oob coexistence. Where the host plane runs (msp-oob.service on Site B), the real
#    table is tested and left alone; elsewhere the RFC table is loaded temporarily.
real_oob=$(echo 'systemctl is-active msp-oob 2>/dev/null' | hsh)
if [ "$real_oob" = active ]; then
  record step4.msp_oob_loaded yes "$(echo 'nft list table inet msp_oob >/dev/null 2>&1 && echo yes || echo no' | hsh)"
else
  record step4.msp_oob_loaded yes "$(val "$(msp_oob_load)" loaded)"
fi
t0=$(val "$(tables)" tables)
echo "systemctl restart proxmox-firewall; sleep 6" | hsh >/dev/null 2>&1
t1=$(val "$(tables)" tables)
record step4.after_pf_restart.proxmox_firewall_table present "$(case "$t1" in *inet/proxmox-firewall*) echo present ;; *) echo missing ;; esac)"
record step4.after_pf_restart.msp_oob_table present "$(case "$t1" in *inet/msp_oob*) echo present ;; *) echo missing ;; esac)"
record step4.tables_unchanged_by_restart "$t0" "$t1"
step1 step4.after_pf_restart.step1
step2 step4.after_pf_restart.step2
step3 step4.after_pf_restart.step3
record step6.guests_on_vmbr0_unchanged_with_msp_oob "$g0" "$(guest_reach)"

# 5. forwarding and nftables.service
h=$(hsh <<'EOF'
echo "vmbr0_forwarding=$(sysctl -n net.ipv4.conf.vmbr0.forwarding)"
echo "nftables_service=$(systemctl is-enabled nftables 2>/dev/null || true)"
echo "nftables_conf_flushes=$(grep -c '^[[:space:]]*flush ruleset' /etc/nftables.conf 2>/dev/null || echo 0)"
echo "br_netfilter=$(lsmod | grep -c '^br_netfilter')"
echo "bridge_nf_call_iptables=$(sysctl -n net.bridge.bridge-nf-call-iptables 2>/dev/null || echo n/a)"
echo "forwarding_source=$(grep -rlE 'ip_forward|forwarding' /etc/sysctl.conf /etc/sysctl.d/ 2>/dev/null | tr '\n' ' ')"
EOF
)
record step5.vmbr0_forwarding 0 "$(val "$h" vmbr0_forwarding)"
nfs=$(val "$h" nftables_service); nff=$(val "$h" nftables_conf_flushes)
record step5.nftables_service_cannot_flush yes "$([ "$nfs" != enabled ] || [ "$nff" = 0 ] && echo yes || echo "no (enabled, flush ruleset in /etc/nftables.conf)")"
echo "        br_netfilter loaded: $(val "$h" br_netfilter), bridge-nf-call-iptables: $(val "$h" bridge_nf_call_iptables), forwarding set in: $(val "$h" forwarding_source)"
record step6.br_netfilter_recorded yes yes

if [ "$real_oob" = active ]; then
  # The production table stays; it must still be there with forwarding on after the restart.
  record cleanup.real_msp_oob_kept "inet/msp_oob 11" "$(val "$(tables)" tables | grep -o 'inet/msp_oob') $(echo 'echo $(sysctl -n net.ipv4.conf.wg-oob.forwarding)$(sysctl -n net.ipv4.conf.vmbr91.forwarding)' | hsh)"
else
  # Remove the temporary msp_oob table again.
  echo 'nft delete table inet msp_oob 2>/dev/null; rm -f /root/cloud-ref/msp_oob-t3.nft; nft list tables | grep -c msp_oob' | hsh > /dev/null 2>&1
  record cleanup.msp_oob_removed "" "$(val "$(tables)" tables | grep -o 'inet/msp_oob')"
fi

printf '{"test":"test-3","site":"%s","timestamp":"%s","checks":[%s],"pass":%s}\n' "$site" "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
