#!/usr/bin/env bash
# edge-nft-check.sh: active check of edge-gw.yml (card edge-nft).
#
#   lab/verify/edge-nft-check.sh site-a
#
# On the gateway (over wg0): msp-edge loaded, forward gate active with ip_forward=1,
# rollback timer gone, VLAN subinterfaces addressed, trunk address-free, unbound on every
# VLAN address. From tenant-a-app-01 (via the inventory's jump through the gateway): its own
# *.msp.internal names resolve, other tenants' and internet names don't (non-recursive),
# NTP answers on the gateway. Test 2 covers isolation and the fail-closed cases.
# Writes evidence/edge-nft-<site>-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
case "${1:-}" in
  site-a) gw=edge-gw-a; tenant=tenant-a-app-01; vlans="101 110 120"; tvlan=110 ;;
  *) echo "usage: $0 site-a" >&2; exit 2 ;;
esac
site=$1
cd "$repo"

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
echo trunk_addr=\$(ip -o addr show dev eth1 | grep -v 'inet6 fe80' | wc -l);
for v in $vlans; do echo vlan\$v=\$(ip -4 -o addr show dev eth1.\$v | awk '{print \$4}'); echo dns\$v=\$(ss -Hlnu \"src 10.90.\$v.1 and sport = :53\" | wc -l); done")
val() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1; }
record gw.msp_edge_table loaded "$(val "$g" table)"
record gw.forward_gate active "$(val "$g" gate)"
record gw.ip_forward 1 "$(val "$g" ip_forward)"
record gw.rollback_timer_gone inactive "$(val "$g" rollback)"
record gw.trunk_address_free 0 "$(val "$g" trunk_addr)"
for v in $vlans; do
  record "gw.vlan$v.address" "10.90.$v.1/24" "$(val "$g" "vlan$v")"
  record "gw.vlan$v.dns_listening" 1 "$(val "$g" "dns$v")"
done

t=$(on "$tenant" "echo reached=yes;
echo own=\$(getent ahostsv4 $tenant.msp.internal | awk 'NR==1{print \$1}');
echo gw=\$(getent ahostsv4 $gw.msp.internal | awk 'NR==1{print \$1}');
echo internet=\$(getent ahostsv4 example.com >/dev/null && echo resolves || echo refused);
echo other_tenant=\$(getent ahostsv4 tenant-b-app-01.msp.internal >/dev/null && echo resolves || echo refused);
echo ntp=\$(timeout 20 chronyd -Q -t 15 'server 10.90.$tvlan.1 iburst maxsamples 1' 2>&1 | grep -q 'System clock wrong by' && echo answers || echo silent)")
record tenant.reachable_via_gateway_jump yes "$(val "$t" reached)"
record tenant.dns_own_name "10.90.$tvlan.21" "$(val "$t" own)"
record tenant.dns_gateway_name "10.90.$tvlan.1" "$(val "$t" gw)"
record tenant.dns_no_recursion refused "$(val "$t" internet)"
record tenant.dns_no_other_tenant refused "$(val "$t" other_tenant)"
record tenant.ntp_on_gateway answers "$(val "$t" ntp)"

printf '{"test":"edge-nft","site":"%s","timestamp":"%s","checks":[%s],"pass":%s}\n' "$site" "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
