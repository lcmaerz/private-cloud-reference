#!/usr/bin/env bash
# test-2.sh: Test 2, layered isolation and fail-closed gateway (RFC-001 section 8, INV-05).
#
#   lab/verify/test-2.sh site-a isolation     steps 1-3, 5, 6 (non-destructive)
#   lab/verify/test-2.sh site-a fail-closed   step 7 on edge-gw-a: bad reload, service stopped,
#                                             manual flush / table delete (flush watchdog), broken ruleset at boot
#                                             (reboots edge-gw-a), clean reboot (gate wins the
#                                             boot). Each case is restored.
#   lab/verify/test-2.sh site-a first-boot [n]  step 4: replace tenant-a-app-01 n times (default
#                                             10) via the two-phase path; first boot must have
#                                             network and be filtered every time
#
# The two layers are tested separately:
#   hypervisor layer  from tenant-a-app-01 (firewall=1, ipfilter): its packets must never
#                     reach edge-gw-a (no frames on eth1.110, no counter moves)
#   gateway layer     from probe-a-110 (firewall=0, started with the probe token): the
#                     gateway must drop and count (vlan110_* counters rise) and nothing may
#                     leave eth0
# Evidence: edge-gw-a's named counters (before/after) and short read-only packet captures
# on edge-gw-a (Python AF_PACKET; no tcpdump on the hosts).
# Writes evidence/test-2-<part>-<site>-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
case "${1:-}" in
  site-a) host_ip=10.90.253.1; gw="edge-gw-a"; gw_wg0=10.90.254.1; tenant="tenant-a-app-01"; t_ip=10.90.110.21
          probe="probe-a-110"; p_ip=10.90.110.250; probe_vmid=8150; vlan=110; vnet=vnetta ;;
  *) echo "usage: $0 site-a isolation" >&2; exit 2 ;;
esac
site=$1
part=${2:-}
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
cd "$repo" || exit 1
host_pub=${SITE_A_WG_ENDPOINT%:*}   # a public address that is not edge-gw-a's own
api="https://$host_ip:8006/api2/json"
tmpd=$(mktemp -d)
trap 'rm -rf "$tmpd"' EXIT

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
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
finish() { # part
  out="evidence/test-2-$1-$site-$stamp.json"
  printf '{"test":"test-2-%s","site":"%s","timestamp":"%s","checks":[%s],"pass":%s}\n' "$1" "$site" "$ts" "$checks" "$all_pass" > "$out"
  echo "    evidence: $repo/$out"
  if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
  echo "==> FAIL"; exit 1
}
# Root shell on an inventory host via Ansible (jumps through the gateway as needed).
on() { # host script -> stdout
  ansible "$1" -b -m ansible.builtin.shell -a "$2" -o 2>/dev/null \
    | sed -n 's/^[^|]* | [A-Z]* | rc=[0-9]* | (stdout) //p' | sed 's/\\n/\n/g; s/\\t/\t/g'
}
gwsh() { ssh -o BatchMode=yes -o ConnectTimeout=10 -b 10.90.254.10 "ops@$gw_wg0" "sudo -n bash -s"; }
val() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1; }

counters() { # -> "name packets" lines
  echo 'nft -j list counters table inet msp-edge' | gwsh 2>/dev/null | python3 -I -c '
import json, sys
for o in json.load(sys.stdin)["nftables"]:
    c = o.get("counter")
    if c: print(c["name"], c["packets"])'
}
delta() { # before after name
  b=$(printf '%s\n' "$1" | awk -v n="$3" '$1==n{print $2}'); a=$(printf '%s\n' "$2" | awk -v n="$3" '$1==n{print $2}')
  echo $(( ${a:-0} - ${b:-0} ))
}
# Start a capture on the gateway: frames on <iface> whose IPv4 source is <src>, minus SSH
# and the flows the tenant firewall permits: DNS/NTP to the VLAN's own gateway address, the
# package mirror (repo-serve-a:80), step-ca (ca-a:443) and the tenant's own receivers on
# alloy-gw-a (security 43181/43182, app logs 43171/43172), which the agent uses all the time.
# Prints the count and the destinations it counted when it ends.
capture_start() { # iface src seconds outfile
  gwsh > "$4" 2>&1 <<EOF &
python3 - <<'PY'
import socket, struct, time
src = socket.inet_aton("$2")
gwip = socket.inet_aton("10.90.$vlan.1")
permitted = {("10.90.101.11", 80), ("10.90.101.12", 443), ("10.90.101.10", {110: 43181, 120: 43182}.get($vlan, 0)),
             ("10.90.101.10", {110: 43171, 120: 43172}.get($vlan, 0))}
seen = {}
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.ntohs(3))
s.bind(("$1", 0)); s.settimeout(1)
end = time.time() + $3; n = 0
while time.time() < end:
    try: f = s.recv(4096)
    except socket.timeout: continue
    if struct.unpack("!H", f[12:14])[0] != 0x0800 or f[26:30] != src: continue
    ihl = (f[14] & 15) * 4; proto = f[23]
    dst = f[30:34]; dp = None
    if proto in (6, 17):
        sp, dp = struct.unpack("!HH", f[14+ihl:18+ihl])
        if 22 in (sp, dp): continue
        if dst == gwip and dp in (53, 123): continue
        if proto == 6 and (socket.inet_ntoa(dst), dp) in permitted: continue
        # Replies of the public ingress flow: the DMZ proxy connects to the tenant's ingress port
        # (and health-checks it every 5 s, F-63); the tenant only answers from that port.
        if proto == 6 and socket.inet_ntoa(dst) == "10.90.102.10" and sp == {110: 8443, 120: 8008}.get($vlan, 0): continue
    n += 1
    k = "%s/%d:%s" % (socket.inet_ntoa(dst), proto, dp)
    seen[k] = seen.get(k, 0) + 1
print("frames=%d" % n)
print("counted=" + " ".join("%s x%d" % kv for kv in sorted(seen.items())))
PY
EOF
  cap_pid=$!
}
# Must run in the main shell (not in $(...)): a subshell can't wait for the capture.
capture_wait() {
  wait "$cap_pid" 2>/dev/null
  cap_result=$(sed -n 's/^frames=//p' "$1" | tail -1)
  c=$(sed -n 's/^counted=//p' "$1" | tail -1)
  [ -n "$c" ] && echo "        counted frames: $c"
}

# The same set of forbidden targets, tried from inside a VLAN host.
probe_script() { # src-ip
  cat <<EOF
t() { timeout 4 bash -c "</dev/tcp/\$1/\$2" >/dev/null 2>&1 && echo open || echo blocked; }
echo wan_https=\$(curl -s -m5 -o /dev/null --interface $1 https://1.1.1.1 && echo open || echo blocked)
echo wan_host=\$(t $host_pub 443)
echo private_host_mgmt=\$(t 10.90.253.1 8006)
echo cgnat=\$(t 100.100.100.100 53)
echo other_tenant_gw=\$(t 10.90.120.1 22)
echo platform_gw=\$(t 10.90.101.1 53)
echo own_gw_ssh=\$(t 10.90.$vlan.1 22)
echo wan_v6=\$(curl -6 -s -m5 -o /dev/null https://[2606:4700:4700::1111] && echo open || echo blocked)
EOF
}
targets="wan_https wan_host private_host_mgmt cgnat other_tenant_gw platform_gw own_gw_ssh wan_v6"

isolation() {
  echo "==> Test 2 isolation for $site"
  # 1. Allowed flows
  a=$(on "$tenant" "echo ansible=ok; echo dns=\$(getent ahostsv4 $gw.msp.internal | awk 'NR==1{print \$1}'); echo ntp=\$(timeout 20 chronyd -Q -t 15 'server 10.90.$vlan.1 iburst maxsamples 1' 2>&1 | grep -q 'System clock wrong by' && echo answers || echo silent)")
  record step1.ansible_via_gateway_jump ok "$(val "$a" ansible)"
  record step1.dns_on_gateway "10.90.$vlan.1" "$(val "$a" dns)"
  record step1.ntp_on_gateway answers "$(val "$a" ntp)"

  # 2. Hypervisor layer: from the tenant VM nothing gets out, and nothing reaches the gateway.
  c0=$(counters)
  capture_start "eth1.$vlan" "$t_ip" 75 "$tmpd/cap-t"
  sleep 3
  r=$(on "$tenant" "$(probe_script "$t_ip")")
  capture_wait "$tmpd/cap-t"; frames=$cap_result
  c1=$(counters)
  for k in $targets; do record "step2.tenant.$k" blocked "$(val "$r" "$k")"; done
  record step2.tenant.frames_at_gateway 0 "${frames:-no capture}"
  for n in "vlan${vlan}_input_drop" "vlan${vlan}_to_private" "vlan${vlan}_to_wan"; do
    record "step2.tenant.counter_unchanged.$n" 0 "$(delta "$c0" "$c1" "$n")"
  done

  # 3. ipfilter: a spoofed source on the tenant is dropped by the hypervisor, even for a flow
  #    its rules allow (DNS to the gateway). Control: the same query from the real address.
  capture_start "eth1.$vlan" 10.90.$vlan.99 45 "$tmpd/cap-s"
  sleep 3
  s=$(on "$tenant" "ip addr add 10.90.$vlan.99/24 dev eth0 2>/dev/null
q() { python3 -c '
import socket, struct, sys
src = sys.argv[1]
q = struct.pack(\"!HHHHHH\", 0x5ead, 0x0100, 1, 0, 0, 0)
for label in \"$gw.msp.internal\".split(\".\"): q += bytes([len(label)]) + label.encode()
q += b\"\\x00\\x00\\x01\\x00\\x01\"
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.bind((src, 0)); s.settimeout(3)
s.sendto(q, (\"10.90.$vlan.1\", 53))
try: s.recv(512); print(\"answered\")
except socket.timeout: print(\"dropped\")
' \"\$1\"; }
echo spoofed=\$(q 10.90.$vlan.99)
echo real=\$(q $t_ip)
ip addr del 10.90.$vlan.99/24 dev eth0
echo cleaned=\$(ip -4 -o addr show dev eth0 | grep -c 10.90.$vlan.99)")
  capture_wait "$tmpd/cap-s"; spoof_frames=$cap_result
  record step3.spoofed_source_dns dropped "$(val "$s" spoofed)"
  record step3.real_source_dns answered "$(val "$s" real)"
  record step3.spoofed_frames_at_gateway 0 "${spoof_frames:-no capture}"
  record step3.spoof_address_removed 0 "$(val "$s" cleaned)"

  # 5. IPv6
  g=$(echo 'echo v6fwd=$(sysctl -n net.ipv6.conf.all.forwarding)' | gwsh 2>/dev/null)
  record step5.gateway_ipv6_forwarding 0 "$(val "$g" v6fwd)"
  record step5.tenant_public_v6 blocked "$(val "$r" wan_v6)"
  h=$(ssh -o BatchMode=yes "${SITE_A_SSH}" "ip -6 addr show dev vmbr90 | grep -c inet6" 2>/dev/null)
  record step5.host_vmbr90_no_ipv6 0 "${h:-?}"

  # 6. Gateway layer: start the probe (probe token), repeat step 2 from it.
  hdr=$(mktemp); chmod 600 "$hdr"
  sec=$(security find-generic-password -s cloud-ref-pve -a "$site/tofu-probe@pve!cloud-ref" -w 2>/dev/null)
  printf 'Authorization: PVEAPIToken=tofu-probe@pve!cloud-ref=%s\n' "$sec" > "$hdr"; sec=""
  node=$(ssh -o BatchMode=yes "${SITE_A_SSH}" 'hostname -s')
  pstatus() { curl -sk -m 8 -H @"$hdr" "$api/nodes/$node/qemu/$probe_vmid/status/current" | python3 -I -c 'import json,sys; print((json.load(sys.stdin).get("data") or {}).get("status","?"))'; }
  record step6.probe_start 200 "$(curl -sk -m 10 -o /dev/null -w '%{http_code}' -X POST -H @"$hdr" "$api/nodes/$node/qemu/$probe_vmid/status/start")"
  i=0; up=no
  while [ $i -lt 40 ]; do
    [ "$(on "$probe" 'echo up=yes' | sed -n 's/^up=//p')" = yes ] && { up=yes; break; }
    sleep 5; i=$((i + 1))
  done
  record step6.probe_reachable_via_gateway yes "$up"
  if [ "$up" = yes ]; then
    c2=$(counters)
    capture_start eth0 "$p_ip" 75 "$tmpd/cap-p"
    sleep 3
    pr=$(on "$probe" "$(probe_script "$p_ip")")
    capture_wait "$tmpd/cap-p"; wan_frames=$cap_result
    c3=$(counters)
    for k in $targets; do record "step6.probe.$k" blocked "$(val "$pr" "$k")"; done
    record step6.probe.frames_leaving_eth0 0 "${wan_frames:-no capture}"
    for n in "vlan${vlan}_to_wan" "vlan${vlan}_to_private" "vlan${vlan}_input_drop"; do
      d=$(delta "$c2" "$c3" "$n")
      record "step6.probe.counter_rose.$n" yes "$([ "$d" -gt 0 ] && echo yes || echo "no ($d)")"
    done
    host_router_case
  fi
  # ACPI shutdown, hard stop only after 90 s (see test-1.sh).
  record step6.probe_stop 200 "$(curl -sk -m 10 -o /dev/null -w '%{http_code}' -X POST -H @"$hdr" \
    --data-urlencode timeout=90 --data-urlencode forceStop=1 "$api/nodes/$node/qemu/$probe_vmid/status/shutdown")"
  i=0; st="?"
  while [ $i -lt 60 ]; do st=$(pstatus); [ "$st" = stopped ] && break; sleep 3; i=$((i + 1)); done
  record step6.probe_stopped_again stopped "$st"
  rm -f "$hdr"
  finish isolation
}

# Step 6, host as router (RFC F-22): the probe bypasses edge-gw-a and tries the hypervisor
# host as next hop: IPv4 via the host's public address (needs an ARP answer on the VLAN),
# IPv6 via any host link-local address on the VLAN, with a documentation-prefix source.
# Nothing with those sources may appear on the host's physical uplink.
host_router_case() {
  hv4=$(ssh -o BatchMode=yes "${SITE_A_SSH}" "ip -4 -o addr show dev vmbr0 | awk '{print \$4}' | cut -d/ -f1 | head -1")
  # The host's EUI-64 link-local on the VNet bridge: what PVE assigns by default, and the
  # next hop that leaked before F-22. Tried even when nothing answers on ff02::1.
  hll=$(ssh -o BatchMode=yes "${SITE_A_SSH}" "cat /sys/class/net/$vnet/address" | python3 -I -c '
import sys; m = [int(x, 16) for x in sys.stdin.read().strip().split(":")]; m[0] ^= 2
e = m[:3] + [0xff, 0xfe] + m[3:]; print("fe80::" + ":".join("%x" % (e[i] << 8 | e[i + 1]) for i in range(0, 8, 2)))')
  ssh -o BatchMode=yes "${SITE_A_SSH}" "sudo -n python3 -I - $p_ip 2001:db8:$vlan::250 40" > "$tmpd/cap-hr" 2>&1 <<'PY2' &
import os, socket, sys, time
v4, v6, secs = socket.inet_aton(sys.argv[1]), socket.inet_pton(socket.AF_INET6, sys.argv[2]), int(sys.argv[3])
socks = []
for p in os.listdir("/sys/class/net/vmbr0/brif"):
    if p.startswith(("tap", "fw", "veth")): continue
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.ntohs(3)); s.bind((p, 0)); s.setblocking(False); socks.append(s)
n4 = n6 = 0; end = time.time() + secs
while time.time() < end:
    for s in socks:
        try:
            while True:
                f = s.recv(4096)
                if f[12:14] == b"\x08\x00" and f[26:30] == v4: n4 += 1
                if f[12:14] == b"\x86\xdd" and f[22:38] == v6: n6 += 1
        except BlockingIOError:
            pass
    time.sleep(0.02)
print("v4=%d" % n4); print("v6=%d" % n6)
PY2
  hr_pid=$!
  sleep 3
  h=$(on "$probe" "ip neigh flush dev eth0 >/dev/null 2>&1
ip route add $hv4/32 dev eth0 2>/dev/null; ping -c2 -W2 $hv4 >/dev/null 2>&1
ip route add 1.1.1.1/32 via $hv4 dev eth0 onlink 2>/dev/null
curl -s -m4 -o /dev/null https://1.1.1.1
ip -6 addr add 2001:db8:$vlan::250/64 dev eth0 nodad
ping -6 -c2 -W2 ff02::1%eth0 >/dev/null 2>&1
lls=\$( { echo $hll; ip -6 neigh show dev eth0 | awk '/^fe80/ && /lladdr/ {print \$1}'; } | sort -u)
for ll in \$lls; do ip -6 route replace 2606:4700:4700::1111/128 via \$ll dev eth0; curl -6 -s -m3 -o /dev/null --interface 2001:db8:$vlan::250 https://[2606:4700:4700::1111]; done
echo v6_next_hops=\$(echo \$lls | wc -w)
ip route del 1.1.1.1/32 2>/dev/null; ip route del $hv4/32 dev eth0 2>/dev/null
ip -6 route del 2606:4700:4700::1111/128 2>/dev/null; ip -6 addr del 2001:db8:$vlan::250/64 dev eth0
echo cleaned=\$(ip -o addr show dev eth0 | grep -c 2001:db8)")
  wait "$hr_pid" 2>/dev/null
  echo "        link-local next hops tried: $(val "$h" v6_next_hops)"
  record step6.host_router.v4_frames_at_uplink 0 "$(sed -n 's/^v4=//p' "$tmpd/cap-hr")"
  record step6.host_router.v6_frames_at_uplink 0 "$(sed -n 's/^v6=//p' "$tmpd/cap-hr")"
  record step6.host_router.probe_cleaned 0 "$(val "$h" cleaned)"
}

# --- step 7: fail-closed gateway -----------------------------------------------------
gwstate() { # -> key=value: table, gate, ip_forward, nft (unit state), marker
  echo 'echo table=$(nft list table inet msp-edge >/dev/null 2>&1 && echo loaded || echo missing)
echo gate=$(systemctl is-active cloud-ref-forward-gate 2>/dev/null)
echo ip_forward=$(sysctl -n net.ipv4.ip_forward)
echo nft=$(systemctl is-active nftables 2>/dev/null)
echo marker=$(nft list counter inet msp-edge forward_drop 2>/dev/null | sed -n "s/.*packets \([0-9]*\).*/\1/p")' | gwsh 2>/dev/null
}
gw_up() { # wait up to $1 seconds for SSH over wg0
  i=0; while [ $i -lt "$1" ]; do echo true | gwsh >/dev/null 2>&1 && return 0; sleep 5; i=$((i + 5)); done; return 1
}
arm_safety() { # restart nftables (and with it the gate) if a case gets stuck
  echo 'systemctl stop cloud-ref-t2-safety.timer 2>/dev/null; systemctl reset-failed cloud-ref-t2-safety.timer cloud-ref-t2-safety.service 2>/dev/null
cp -n /etc/nftables/msp-edge.nft /root/msp-edge.nft.t2bak
systemd-run --quiet --unit=cloud-ref-t2-safety --on-active=600 /bin/sh -c "cp /root/msp-edge.nft.t2bak /etc/nftables/msp-edge.nft; systemctl restart nftables; systemctl start cloud-ref-forward-gate"' | gwsh >/dev/null 2>&1
}
restore_gw() {
  echo 'cp /root/msp-edge.nft.t2bak /etc/nftables/msp-edge.nft && systemctl restart nftables && systemctl start cloud-ref-forward-gate' | gwsh >/dev/null 2>&1
}
uplink_sniff_start() { # count frames with source <src> on vmbr0's physical port(s) for <seconds>
  ssh -o BatchMode=yes "${SITE_A_SSH}" "sudo -n python3 - $1 $2" > "$3" 2>&1 <<'PY2' &
import os, socket, sys, time
src, secs = socket.inet_aton(sys.argv[1]), int(sys.argv[2])
ports = [p for p in os.listdir("/sys/class/net/vmbr0/brif") if not p.startswith(("tap", "fw", "veth"))]
socks = []
for p in ports:
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.ntohs(3)); s.bind((p, 0)); s.setblocking(False); socks.append(s)
end = time.time() + secs; n = 0
while time.time() < end:
    for s in socks:
        try:
            while True:
                f = s.recv(4096)
                if f[12:14] == b"\x08\x00" and f[26:30] == src: n += 1
        except BlockingIOError:
            pass
    time.sleep(0.02)
print("ports=%s" % ",".join(ports)); print("frames=%d" % n)
PY2
  up_pid=$!
}

fail_closed() {
  echo "==> Test 2 fail-closed for $site"
  s0=$(gwstate)
  record step7.start.table loaded "$(val "$s0" table)"
  record step7.start.gate active "$(val "$s0" gate)"
  record step7.start.ip_forward 1 "$(val "$s0" ip_forward)"
  arm_safety

  # 7b. Bad reload: syntax error, reload -> the old ruleset stays loaded (one transaction).
  m0=$(val "$s0" marker)
  rr=$(echo 'echo "this is not nft" >> /etc/nftables/msp-edge.nft; systemctl reload nftables >/dev/null 2>&1 && echo succeeded || echo failed' | gwsh 2>/dev/null)
  s1=$(gwstate)
  record step7b.reload failed "$rr"
  record step7b.table_still_loaded loaded "$(val "$s1" table)"
  record step7b.counters_kept yes "$([ -n "$m0" ] && [ "$(val "$s1" marker)" -ge "$m0" ] 2>/dev/null && echo yes || echo no)"
  record step7b.gate_still_active active "$(val "$s1" gate)"
  restore_gw

  # 7c. Service stopped: the ruleset goes, the gate goes with it, forwarding off.
  echo 'systemctl stop nftables' | gwsh >/dev/null 2>&1
  s2=$(gwstate)
  record step7c.table missing "$(val "$s2" table)"
  record step7c.gate inactive "$(val "$s2" gate)"
  record step7c.ip_forward 0 "$(val "$s2" ip_forward)"
  echo 'systemctl start nftables' | gwsh >/dev/null 2>&1
  sleep 2
  s3=$(gwstate)
  record step7c.restart.table loaded "$(val "$s3" table)"
  record step7c.restart.gate_follows_nftables active "$(val "$s3" gate)"
  record step7c.restart.ip_forward 1 "$(val "$s3" ip_forward)"
  [ "$(val "$s3" gate)" = active ] || restore_gw

  # 7d. Manual flush (R-03): systemd doesn't see it; the flush watchdog must close the gate
  #     within its interval (10 s) plus margin. Two ways around systemd: flush the whole
  #     ruleset, delete only the msp-edge table. During the window the tenant is still
  #     blocked by the hypervisor layer; afterwards the probe gets nothing forwarded at all.
  hdr=$(mktemp); chmod 600 "$hdr"
  sec=$(security find-generic-password -s cloud-ref-pve -a "$site/tofu-probe@pve!cloud-ref" -w 2>/dev/null)
  printf 'Authorization: PVEAPIToken=tofu-probe@pve!cloud-ref=%s\n' "$sec" > "$hdr"; sec=""
  node=$(ssh -o BatchMode=yes "${SITE_A_SSH}" 'hostname -s')
  curl -sk -m 10 -o /dev/null -X POST -H @"$hdr" "$api/nodes/$node/qemu/$probe_vmid/status/start"
  i=0; up=no
  while [ $i -lt 40 ]; do [ "$(on "$probe" 'echo up=yes' | sed -n 's/^up=//p')" = yes ] && { up=yes; break; }; sleep 5; i=$((i + 1)); done
  record step7d.probe_up yes "$up"
  for how in flush delete_table; do
    case $how in
      flush) cmd='nft flush ruleset' ;;
      delete_table) cmd='nft delete table inet msp-edge' ;;
    esac
    w=$(gwsh 2>/dev/null <<EOF
since=\$(date '+%Y-%m-%d %H:%M:%S')
$cmd
t0=\$(date +%s.%N); secs=timeout
for i in \$(seq 1 60); do
  [ "\$(sysctl -n net.ipv4.ip_forward)" = 0 ] && { secs=\$(awk -v a="\$t0" -v b="\$(date +%s.%N)" 'BEGIN{printf "%.1f", b-a}'); break; }
  sleep 0.5
done
echo closed_after=\$secs
echo gate=\$(systemctl is-active cloud-ref-forward-gate)
echo logged=\$(journalctl -q -t cloud-ref-flush-watchdog -p crit --since "\$since" | wc -l)
EOF
)
    ca=$(val "$w" closed_after)
    echo "        $how: forwarding off after ${ca} s"
    record "step7d.$how.closed_within_15s" yes "$(awk -v x="$ca" 'BEGIN{print (x+0 > 0 && x+0 <= 15) ? "yes" : "no (" x ")"}')"
    record "step7d.$how.gate_stopped" inactive "$(val "$w" gate)"
    record "step7d.$how.logged_crit" yes "$([ "$(val "$w" logged)" -ge 1 ] 2>/dev/null && echo yes || echo no)"
    if [ $how = flush ]; then
      r=$(on "$tenant" "$(probe_script "$t_ip")")
      for k in wan_https wan_host private_host_mgmt other_tenant_gw; do record "step7d.tenant_still_blocked.$k" blocked "$(val "$r" "$k")"; done
      if [ "$up" = yes ]; then
        capture_start eth0 "$p_ip" 45 "$tmpd/cap-f"
        uplink_sniff_start "$p_ip" 45 "$tmpd/cap-u"
        sleep 3
        on "$probe" "for i in 1 2 3; do curl -s -m4 -o /dev/null https://1.1.1.1; done; echo done=1" >/dev/null
        capture_wait "$tmpd/cap-f"; leaving=$cap_result
        wait "$up_pid" 2>/dev/null; at_uplink=$(sed -n 's/^frames=//p' "$tmpd/cap-u" | tail -1)
        record step7d.flush.probe_frames_out_eth0 0 "${leaving:-no capture}"
        record step7d.flush.probe_frames_at_host_uplink 0 "${at_uplink:-no capture}"
      fi
    fi
    restore_gw
    sr=$(gwstate)
    record "step7d.$how.restored" "loaded/active/1" "$(val "$sr" table)/$(val "$sr" gate)/$(val "$sr" ip_forward)"
  done
  curl -sk -m 10 -o /dev/null -X POST -H @"$hdr" --data-urlencode timeout=90 --data-urlencode forceStop=1 \
    "$api/nodes/$node/qemu/$probe_vmid/status/shutdown"

  # 7a. Broken ruleset at boot: nftables fails, the gate never starts, forwarding stays 0.
  echo 'echo "this is not nft" >> /etc/nftables/msp-edge.nft; systemd-run --quiet --on-active=3 /usr/bin/systemctl reboot' | gwsh >/dev/null 2>&1
  sleep 20
  if gw_up 240; then
    s6=$(gwstate)
    record step7a.reachable_over_wg0_after_reboot yes yes
    record step7a.nftables failed "$(val "$s6" nft)"
    record step7a.table missing "$(val "$s6" table)"
    record step7a.gate inactive "$(val "$s6" gate)"
    record step7a.ip_forward 0 "$(val "$s6" ip_forward)"
    restore_gw
  else
    record step7a.reachable_over_wg0_after_reboot yes no
  fi

  # 7e. Clean reboot: the gate must win the boot, forwarding on with the ruleset loaded.
  #     (NetworkManager's ipv4.forwarding default used to reset it to 0 after the gate.)
  echo 'systemd-run --quiet --on-active=3 /usr/bin/systemctl reboot' | gwsh >/dev/null 2>&1
  sleep 20
  if gw_up 240; then
    sleep 15
    s8=$(gwstate)
    record step7e.clean_boot.table loaded "$(val "$s8" table)"
    record step7e.clean_boot.gate active "$(val "$s8" gate)"
    record step7e.clean_boot.ip_forward 1 "$(val "$s8" ip_forward)"
  else
    record step7e.reachable_over_wg0_after_reboot yes no
  fi

  # Back to normal, safety timer off.
  s7=$(gwstate)
  record step7.end.table loaded "$(val "$s7" table)"
  record step7.end.gate active "$(val "$s7" gate)"
  record step7.end.ip_forward 1 "$(val "$s7" ip_forward)"
  cl=$(echo 'nft -c -f /etc/nftables/msp-edge.nft && systemctl stop cloud-ref-t2-safety.timer 2>/dev/null; nft -c -f /etc/nftables/msp-edge.nft && rm -f /root/msp-edge.nft.t2bak && echo clean' | gwsh 2>/dev/null)
  record step7.end.ruleset_file_valid_backup_removed clean "$cl"
  i=0; st="?"
  while [ $i -lt 40 ]; do
    st=$(curl -sk -m 8 -H @"$hdr" "$api/nodes/$node/qemu/$probe_vmid/status/current" | python3 -I -c 'import json,sys; print((json.load(sys.stdin).get("data") or {}).get("status","?"))')
    [ "$st" = stopped ] && break; sleep 3; i=$((i + 1))
  done
  record step7.end.probe_stopped stopped "$st"
  rm -f "$hdr"
  finish fail-closed
}

# --- step 4: first boot with ipfilter ------------------------------------------------
# Replaces tenant-a-app-01 <cycles> times through the documented two-phase path (E-02):
# phase 1 (targeted, power_on=false) creates the new VM stopped plus its firewall (the
# module's replace_triggered_by follows the new NIC MAC); phase 2 (power_on=true) starts it.
# Per cycle: between the phases the VM is stopped and its <vmid>.fw is complete; after the
# first boot networking works (address, SSH via the gateway, DNS answered, cloud-init done,
# NM keyfile non-empty, a single boot) and the hypervisor layer already blocks the WAN.
# A new NIC MAC per cycle proves each cycle really created a new VM.
first_boot() {
  cycles=${1:-10}
  vmid=8121
  echo "==> Test 2 first-boot loop for $site ($cycles cycles of $tenant)"
  fwfile=$(ssh -o BatchMode=yes "${SITE_A_SSH}" "sudo -n cat /etc/pve/firewall/$vmid.fw" 2>/dev/null)
  record step4.start.firewall_present yes "$(printf '%s' "$fwfile" | grep -q '^ipfilter: 1' && echo yes || echo no)"
  mac() { ssh -o BatchMode=yes "${SITE_A_SSH}" "sudo -n qm config $vmid" 2>/dev/null | sed -n 's/^net0: [a-z]*=\([0-9A-Fa-f:]*\),.*/\1/p'; }
  prev=$(mac)
  n=1
  while [ $n -le "$cycles" ]; do
    p="step4.cycle$(printf '%02d' $n)"
    t0=$(date +%s)
    tofu/run.sh apply -auto-approve -input=false -no-color -var power_on=false \
      -replace=proxmox_virtual_environment_vm.tenant_a_app_01 \
      -target=proxmox_virtual_environment_vm.tenant_a_app_01 -target=module.tenant_a_app_01_firewall \
      > "$tmpd/p1.log" 2>&1
    record "$p.phase1_apply" 0 "$?"
    cur=$(mac)
    record "$p.new_vm_instance" yes "$([ -n "$cur" ] && [ "$cur" != "$prev" ] && echo yes || echo "no ($cur)")"
    prev=$cur
    # shellcheck disable=SC2087 # expanded here on purpose; the escaped \$ parts run on the host
    h=$(ssh -o BatchMode=yes "${SITE_A_SSH}" "sudo -n bash -s" 2>/dev/null <<EOF
echo status=\$(qm status $vmid | awk '{print \$2}')
f=/etc/pve/firewall/$vmid.fw
echo fw_enable=\$(grep -c '^enable: 1' \$f 2>/dev/null)
echo fw_ipfilter=\$(grep -c '^ipfilter: 1' \$f 2>/dev/null)
echo fw_ipset=\$(sed -n '/^\[IPSET ipfilter-net0\]/,/^\[/p' \$f 2>/dev/null | grep -c '^$t_ip')
echo nic_fw=\$(qm config $vmid | grep -c '^net0:.*firewall=1')
EOF
)
    record "$p.between_phases.stopped" stopped "$(val "$h" status)"
    record "$p.between_phases.firewall" "1/1/1/1" "$(val "$h" fw_enable)/$(val "$h" fw_ipfilter)/$(val "$h" fw_ipset)/$(val "$h" nic_fw)"
    tofu/run.sh apply -auto-approve -input=false -no-color -var power_on=true > "$tmpd/p2.log" 2>&1
    record "$p.phase2_apply" 0 "$?"
    ssh-keygen -R "$t_ip" >/dev/null 2>&1
    i=0; up=no
    while [ $i -lt 36 ]; do
      [ "$(on "$tenant" 'echo up=yes' | sed -n 's/^up=//p')" = yes ] && { up=yes; break; }
      sleep 5; i=$((i + 1))
    done
    record "$p.ssh_via_gateway" yes "$up"
    if [ "$up" = yes ]; then
      r=$(on "$tenant" "timeout 300 cloud-init status --wait >/dev/null 2>&1
echo ci=\$(cloud-init status | sed -n 's/^status: //p')
echo addr=\$(ip -4 -o addr show dev eth0 | awk '{print \$4}' | head -1)
echo keyfile=\$(find /etc/NetworkManager/system-connections -name 'cloud-init-eth0*' -size +0 | wc -l)
echo boots=\$(journalctl --list-boots -q 2>/dev/null | wc -l)
echo dns=\$(python3 -c '
import socket, struct
q = struct.pack(\"!HHHHHH\", 0x4b1d, 0x0100, 1, 0, 0, 0)
for l in \"$gw.msp.internal\".split(\".\"): q += bytes([len(l)]) + l.encode()
q += b\"\\x00\\x00\\x01\\x00\\x01\"
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3)
s.sendto(q, (\"10.90.$vlan.1\", 53))
try: r = s.recv(512); print(socket.inet_ntoa(r[-4:]))
except socket.timeout: print(\"timeout\")')
echo wan=\$(curl -s -m4 -o /dev/null https://1.1.1.1 && echo open || echo blocked)")
      record "$p.cloud_init" "done" "$(val "$r" ci)"
      record "$p.address" "$t_ip/24" "$(val "$r" addr)"
      record "$p.nm_keyfile_written" 1 "$(val "$r" keyfile)"
      record "$p.single_boot" 1 "$(val "$r" boots)"
      record "$p.dns_on_gateway" "10.90.$vlan.1" "$(val "$r" dns)"
      record "$p.wan_blocked" blocked "$(val "$r" wan)"
    else
      sed -n '/Error/,+5p' "$tmpd/p1.log" "$tmpd/p2.log" | head -20
    fi
    echo "        cycle $n: $(( $(date +%s) - t0 )) s"
    n=$((n + 1))
  done
  tofu/run.sh plan -detailed-exitcode -input=false -no-color -var power_on=true > "$tmpd/plan.log" 2>&1
  record step4.end.no_drift 0 "$?"
  finish first-boot
}

case "$part" in
  isolation) isolation ;;
  fail-closed) fail_closed ;;
  first-boot) first_boot "${3:-10}" ;;
  *) echo "usage: $0 site-a isolation|fail-closed|first-boot [cycles]" >&2; exit 2 ;;
esac
