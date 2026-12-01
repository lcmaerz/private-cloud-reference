#!/usr/bin/env bash
# sdn-check.sh: active check of the sdn stage.
#
#   lab/verify/sdn-check.sh site-a
#
# On the host: vmbr90 is VLAN-aware, has no physical port, no IPv4/IPv6 address and IPv6 is
# disabled on it (Test 2 step 5); every VNet bridge exists. Through the API, with each token
# from the Keychain: the tenant may use only its own VNet (not the other tenant's, not vmbr0,
# not vmbr90); the platform token may use vmbr0 and vmbr90 but no tenant VNet.
# Writes evidence/sdn-<site>-<timestamp>.json (local, gitignored). Bash 3.2 (stock macOS).
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)

case "${1:-}" in
  site-a) host_ip=10.90.253.1; own=vnetta; other=vnettb ;;
  site-b) host_ip=10.90.253.2; own=vnetadr; other=vnetbdr ;;
  *) echo "usage: $0 site-a|site-b" >&2; exit 2 ;;
esac
site=$1
[ -f "$repo/.env" ] || { echo "missing $repo/.env" >&2; exit 1; }
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
case "$site" in
  site-a) target=${SITE_A_SSH:-} ;;
  *) target=${SITE_B_SSH:-} ;;
esac
sudo="sudo -n "
[ "${target%@*}" = "root" ] && sudo=""
api="https://$host_ip:8006/api2/json"
zone=cloudref

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$repo/evidence"
out="$repo/evidence/sdn-$site-$stamp.json"
hdr=$(mktemp)
chmod 600 "$hdr"
trap 'rm -f "$hdr"' EXIT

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
use_token() { # user
  secret=$(security find-generic-password -s cloud-ref-pve -a "$site/$1!cloud-ref" -w 2>/dev/null) || secret=""
  [ -n "$secret" ] || { : > "$hdr"; return 1; }
  printf 'Authorization: PVEAPIToken=%s!cloud-ref=%s\n' "$1" "$secret" > "$hdr"
  secret=""
}
can_use() { # acl path -> yes|no (the token's own effective SDN.Use there)
  curl -sk --max-time 8 -G -H @"$hdr" --data-urlencode "path=$1" "$api/access/permissions" 2>/dev/null \
    | python3 -I -c '
import json, sys
try:
    d = json.load(sys.stdin).get("data") or {}
except ValueError:
    print("bad response"); sys.exit()
print("yes" if (d.get(sys.argv[1]) or {}).get("SDN.Use") else "no")' "$1"
}

echo "==> sdn check for $site ($host_ip)"

# shellcheck disable=SC2087 # expanded here on purpose; the escaped \$ parts run on the host
host=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" "${sudo}bash -s" 2>/dev/null <<EOF
b=vmbr90
echo "vlan_aware=\$(ip -d link show \$b 2>/dev/null | grep -q 'vlan_filtering 1' && echo yes || echo no)"
echo "addresses=\$(ip -o addr show dev \$b 2>/dev/null | awk '{print \$4}' | tr '\n' ' ' | sed 's/ \$//')"
echo "ipv6_disabled=\$(sysctl -n net.ipv6.conf.\$b.disable_ipv6 2>/dev/null)"
echo "physical_ports=\$(ip -o link show master \$b 2>/dev/null | awk -F': ' '{print \$2}' | sed 's/@.*//' | grep -vE '^(vnet|tap|fwpr|veth)' | tr '\n' ' ' | sed 's/ \$//')"
for v in $own $other; do echo "bridge_\$v=\$(ip link show \$v >/dev/null 2>&1 && echo up || echo missing)"; done
# F-22: the host is not a router on guest networks.
for v in \$b $own $other; do echo "router_\$v=\$(ip -o addr show dev \$v 2>/dev/null | wc -l)/\$(sysctl -n net.ipv6.conf.\$v.disable_ipv6 2>/dev/null)/\$(sysctl -n net.ipv4.conf.\$v.forwarding 2>/dev/null)"; done
EOF
)
val() { printf '%s\n' "$host" | sed -n "s/^$1=//p"; }
record host.vmbr90_vlan_aware yes "$(val vlan_aware)"
record host.vmbr90_no_address "" "$(val addresses)"
record host.vmbr90_ipv6_disabled 1 "$(val ipv6_disabled)"
record host.vmbr90_no_physical_port "" "$(val physical_ports)"
for v in $own $other; do record "host.bridge_$v" up "$(val "bridge_$v")"; done
# addresses / IPv6 disabled / IPv4 forwarding
for v in vmbr90 $own $other; do record "host.not_a_router_on_$v" "0/1/0" "$(val "router_$v")"; done

if use_token tofu-tenant@pve; then
  record tenant.use_own_vnet yes "$(can_use "/sdn/zones/$zone/$own")"
  [ -n "$other" ] && record tenant.use_other_vnet no "$(can_use "/sdn/zones/$zone/$other")"
  record tenant.use_vmbr0 no "$(can_use /sdn/zones/localnetwork/vmbr0)"
  record tenant.use_vmbr90 no "$(can_use /sdn/zones/localnetwork/vmbr90)"
else
  record tenant.keychain present missing
fi
if [ "$site" = site-a ]; then
  if use_token tofu-tenant-b@pve; then
    record tenant_b.use_own_vnet yes "$(can_use "/sdn/zones/$zone/vnettb")"
    record tenant_b.use_tenant_a_vnet no "$(can_use "/sdn/zones/$zone/vnetta")"
    record tenant_b.use_vmbr0 no "$(can_use /sdn/zones/localnetwork/vmbr0)"
    record tenant_b.use_vmbr90 no "$(can_use /sdn/zones/localnetwork/vmbr90)"
  else
    record tenant_b.keychain present missing
  fi
fi
if use_token tofu-platform@pve; then
  record platform.use_vmbr0 yes "$(can_use /sdn/zones/localnetwork/vmbr0)"
  record platform.use_vmbr90 yes "$(can_use /sdn/zones/localnetwork/vmbr90)"
  record platform.use_tenant_vnet no "$(can_use "/sdn/zones/$zone/$own")"
else
  record platform.keychain present missing
fi
: > "$hdr"

printf '{"test":"sdn","site":"%s","target":"%s","timestamp":"%s","checks":[%s],"pass":%s}\n' \
  "$site" "$host_ip" "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
