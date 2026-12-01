#!/usr/bin/env bash
# edge-nft-check.sh: active check of edge-gw.yml (card edge-nft).
#
#   lab/verify/edge-nft-check.sh site-a|site-b
#
# On the gateway (over wg0): msp-edge loaded, forward gate active with ip_forward=1,
# rollback timer gone, flush watchdog running, VLAN subinterfaces addressed, trunk address-free, unbound on every
# VLAN address. From tenant-a-app-01 (via the inventory's jump through the gateway): its own
# *.msp.internal names resolve, other tenants' and internet names don't (non-recursive),
# NTP answers on the gateway. Test 2 covers isolation and the fail-closed cases.
# Writes evidence/edge-nft-<site>-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
case "${1:-}" in
  site-a) gw="edge-gw-a"; tenant="tenant-a-app-01"; vlans="101 110 120"; tvlan=110 ;;
  # No tenant VM on Site B yet (tenant-a-dr-01 is v0.2): gateway half only.
  site-b) gw=edge-gw-b; tenant=""; vlans="201 210"; tvlan=210 ;;
  *) echo "usage: $0 site-a|site-b" >&2; exit 2 ;;
esac
site=$1
cd "$repo" || exit 1

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/edge-nft-$site-$stamp.json"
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
# Run a script as root on an inventory host; prints key=value lines.
on() { # host script
  ansible "$1" -b -m ansible.builtin.shell -a "$2" -o 2>/dev/null \
    | sed -n 's/^[^|]* | CHANGED | rc=[0-9]* | (stdout) //p' | sed 's/\\n/\n/g'
}

echo "==> edge-nft check for $site"
g=$(on "$gw" "echo table=\$(nft list table inet msp-edge >/dev/null 2>&1 && echo loaded || echo missing);
echo gate=\$(systemctl is-active cloud-ref-forward-gate);
echo ip_forward=\$(sysctl -n net.ipv4.ip_forward);
echo rollback=\$(systemctl is-active cloud-ref-nft-rollback.timer 2>/dev/null || true);
echo watchdog=\$(systemctl is-active cloud-ref-flush-watchdog.timer);
echo watchdog_result=\$(systemctl show -P Result cloud-ref-flush-watchdog.service);
echo watchdog_age=\$(( \$(cut -d. -f1 /proc/uptime) - \$(systemctl show -P ExecMainExitTimestampMonotonic cloud-ref-flush-watchdog.service) / 1000000 ));
echo trunk_addr=\$(ip -o addr show dev eth1 | grep -v 'inet6 fe80' | wc -l);
for v in $vlans; do echo vlan\$v=\$(ip -4 -o addr show dev eth1.\$v | awk '{print \$4}'); echo dns\$v=\$(ss -Hlnu \"src 10.90.\$v.1 and sport = :53\" | wc -l); done")
val() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1; }
record gw.msp_edge_table loaded "$(val "$g" table)"
record gw.forward_gate active "$(val "$g" gate)"
record gw.ip_forward 1 "$(val "$g" ip_forward)"
record gw.rollback_timer_gone inactive "$(val "$g" rollback)"
record gw.flush_watchdog_timer active "$(val "$g" watchdog)"
record gw.flush_watchdog_last_run success "$(val "$g" watchdog_result)"
record gw.flush_watchdog_ran_last_30s yes "$([ "$(val "$g" watchdog_age)" -ge 0 ] 2>/dev/null && [ "$(val "$g" watchdog_age)" -le 30 ] && echo yes || echo "no ($(val "$g" watchdog_age) s)")"
record gw.trunk_address_free 0 "$(val "$g" trunk_addr)"
for v in $vlans; do
  record "gw.vlan$v.address" "10.90.$v.1/24" "$(val "$g" "vlan$v")"
  record "gw.vlan$v.dns_listening" 1 "$(val "$g" "dns$v")"
done

if [ -n "$tenant" ]; then
# DNS is queried at the gateway directly: getent would answer the VM's own name from
# /etc/hosts (cloud-init writes it there).
t=$(on "$tenant" "echo reached=yes;
q() { python3 -c '
import socket, struct, sys
name = sys.argv[1]
q = struct.pack(\"!HHHHHH\", 0x1d2c, 0x0100, 1, 0, 0, 0)
for l in name.split(\".\"): q += bytes([len(l)]) + l.encode()
q += b\"\\x00\\x00\\x01\\x00\\x01\"
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3)
s.sendto(q, (\"10.90.$tvlan.1\", 53))
try: r = s.recv(512)
except socket.timeout: print(\"timeout\"); sys.exit()
rcode = r[3] & 15; an = struct.unpack(\"!H\", r[6:8])[0]
if rcode == 5: print(\"refused\")
elif rcode or not an: print(\"rcode%d\" % rcode)
else: print(socket.inet_ntoa(r[-4:]))
' \"\$1\"; }
echo own=\$(q $tenant.msp.internal);
echo gw=\$(q $gw.msp.internal);
echo internet=\$(q example.com);
echo other_tenant=\$(q tenant-b-app-01.msp.internal);
echo ntp=\$(timeout 20 chronyd -Q -t 15 'server 10.90.$tvlan.1 iburst maxsamples 1' 2>&1 | grep -q 'System clock wrong by' && echo answers || echo silent)")
record tenant.reachable_via_gateway_jump yes "$(val "$t" reached)"
record tenant.dns_own_name "10.90.$tvlan.21" "$(val "$t" own)"
record tenant.dns_gateway_name "10.90.$tvlan.1" "$(val "$t" gw)"
record tenant.dns_no_recursion refused "$(val "$t" internet)"
# msp.internal is a static zone in each VLAN's view: another tenant's name doesn't exist
# there (NXDOMAIN, same answer as for any made-up name), so nothing about it leaks.
record tenant.dns_no_other_tenant rcode3 "$(val "$t" other_tenant)"
record tenant.ntp_on_gateway answers "$(val "$t" ntp)"
fi

# Plane 3: the other site's gateway answers on wg0 (liveness only; nothing is forwarded).
# bash 3.2 cannot parse a case inside $( ).
peer=10.90.254.1; [ "$gw" = edge-gw-a ] && peer=10.90.254.2
p=$(on "$gw" "echo inter_site=\$(ping -c3 -W2 $peer >/dev/null 2>&1 && echo answers || echo silent)")
record gw.inter_site_wg0_peer answers "$(val "$p" inter_site)"

printf '{"test":"edge-nft","site":"%s","timestamp":"%s","checks":[%s],"pass":%s}\n' "$site" "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
