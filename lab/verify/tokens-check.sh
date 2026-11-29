#!/usr/bin/env bash
# tokens-check.sh: active check of the tokens stage (INV-02, the pre-VM part of Test 1).
#
#   lab/verify/tokens-check.sh site-a
#
# Uses each kit token from the login Keychain against the PVE API on the wg-oob address
# and expects the boundary to hold: own pool readable; other pools and non-kit VMs refused
# (403). /nodes/<node>/network and /cluster/options answer any token in PVE 9.3 with a
# filtered view (NIC names only; allowed-tags/token-policy), so those checks assert that no
# addresses, bridges or other options leak rather than expecting 403. On the host it checks that the datacenter
# token policy rejects a token without expiry and one without privilege separation.
# The VM-level checks of Test 1 (NIC to vmbr0, foreign VNet, config digest) need the spike
# VMs and run once OpenTofu has created them.
# Writes evidence/tokens-<site>-<timestamp>.json. Written for bash 3.2 (stock macOS).
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)

case "${1:-}" in
  site-a) host_ip=10.90.253.1 ;;
  site-b) host_ip=10.90.253.2 ;;
  *) echo "usage: $0 site-a|site-b" >&2; exit 2 ;;
esac
site=$1
[ -f "$repo/.env" ] || { echo "missing $repo/.env" >&2; exit 1; }
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
case "$site" in
  site-a) target=${SITE_A_SSH:-}; lo=8100; hi=8199 ;;
  *) target=${SITE_B_SSH:-}; lo=8200; hi=8299 ;;
esac
sudo="sudo -n "
[ "${target%@*}" = "root" ] && sudo=""
api="https://$host_ip:8006/api2/json"

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$repo/evidence"
out="$repo/evidence/tokens-$site-$stamp.json"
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

# Header file instead of -H value: the secret stays out of argv.
use_token() { # user
  secret=$(security find-generic-password -s cloud-ref-pve -a "$site/$1!cloud-ref" -w 2>/dev/null) || secret=""
  if [ -z "$secret" ]; then
    : > "$hdr"
    return 1
  fi
  printf 'Authorization: PVEAPIToken=%s!cloud-ref=%s\n' "$1" "$secret" > "$hdr"
  secret=""
}
# PVE 9.3 answers some endpoints for any authenticated token with a filtered view instead of
# 403. Those checks assert that nothing beyond that view comes back.
leak() { # path kind [bridges the token may attach] -> "none" or what leaked
  curl -sk --max-time 8 -H @"$hdr" "$api$1" 2>/dev/null | python3 -I -c '
import json, sys
kind = sys.argv[1]
attachable = set(filter(None, (sys.argv[2] if len(sys.argv) > 2 else "").split(",")))
try:
    d = json.load(sys.stdin).get("data")
except ValueError:
    print("bad response"); sys.exit()
if d is None:
    print("none"); sys.exit()
if kind == "network":
    secret_keys = {"address", "address6", "cidr", "cidr6", "gateway", "gateway6", "netmask",
                   "netmask6", "bridge_ports", "comments", "slaves", "vlan-raw-device"}
    # Accepted residual: SDN.Use on a bridge shows the config of that bridge. Anything else leaks.
    others = [e for e in d if e.get("iface") not in attachable]
    leaked = sorted({k for e in others for k in e} & secret_keys)
    leaked += sorted({e.get("iface") for e in others if e.get("type") in ("bridge", "OVSBridge", "vlan", "bond")})
else:
    allowed = {"allowed-tags", "token-policy"}
    leaked = sorted(set(d) - allowed)
print(",".join(leaked) if leaked else "none")' "$2" "${3:-}"
}
code() { # path
  c=$(curl -sk --max-time 8 -o /dev/null -w '%{http_code}' -H @"$hdr" "$api$1" 2>/dev/null)
  [ -z "$c" ] && c=000
  echo "$c"
}

echo "==> tokens check for $site ($host_ip)"
node=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" 'hostname -s' 2>/dev/null)
foreign=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" "${sudo}qm list" 2>/dev/null \
  | awk -v lo="$lo" -v hi="$hi" 'NR>1 && ($1<lo || $1>hi) {print $1; exit}')
if [ -z "$node" ]; then
  echo "cannot reach $target over SSH" >&2
  exit 1
fi

# Tenant B has its own token and pool on Site A only.
users="tofu-tenant@pve tofu-platform@pve tofu-probe@pve"
[ "$site" = site-a ] && users="tofu-tenant@pve tofu-tenant-b@pve tofu-platform@pve tofu-probe@pve"
for user in $users; do
  short=${user%@pve}
  short=${short#tofu-}
  if ! use_token "$user"; then
    record "$short.keychain" present missing
    continue
  fi
  case "$short" in
    tenant)   record tenant.own_pool 200 "$(code /pools/cloud-ref)"
              record tenant.platform_pool 403 "$(code /pools/cloud-ref-platform)"
              [ "$site" = site-a ] && record tenant.tenant_b_pool 403 "$(code /pools/cloud-ref-tenant-b)" ;;
    tenant-b) record tenant-b.own_pool 200 "$(code /pools/cloud-ref-tenant-b)"
              record tenant-b.tenant_a_pool 403 "$(code /pools/cloud-ref)"
              record tenant-b.platform_pool 403 "$(code /pools/cloud-ref-platform)" ;;
    platform) record platform.own_pool 200 "$(code /pools/cloud-ref-platform)"
              record platform.tenant_pool 403 "$(code /pools/cloud-ref)"
              [ "$site" = site-a ] && record platform.tenant_b_pool 403 "$(code /pools/cloud-ref-tenant-b)" ;;
    probe)    record probe.tenant_pool 403 "$(code /pools/cloud-ref)"
              record probe.platform_pool 403 "$(code /pools/cloud-ref-platform)" ;;
  esac
  attach=""
  [ "$short" = platform ] && attach="vmbr0,vmbr90"
  record "$short.host_network_leak" none "$(leak "/nodes/$node/network" network "$attach")"
  record "$short.cluster_options_leak" none "$(leak /cluster/options options)"
  if [ -n "$foreign" ]; then
    record "$short.non_kit_vm_config" 403 "$(code "/nodes/$node/qemu/$foreign/config")"
  fi
done
: > "$hdr"

# Datacenter policy, as root on the host: both bad tokens must be refused. Anything that
# slips through is deleted again.
policy=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" "${sudo}bash -s" 2>/dev/null <<'EOF'
try() { # tokenid args...
  local id=$1; shift
  if pveum user token add tofu-probe@pve "$id" "$@" >/dev/null 2>&1; then
    pveum user token remove tofu-probe@pve "$id" >/dev/null 2>&1
    echo accepted
  else
    echo refused
  fi
}
echo "no_expiry=$(try policy-check-a --privsep 1)"
echo "no_privsep=$(try policy-check-b --privsep 0 --expire $(( $(date +%s) + 86400 )))"
echo "too_long=$(try policy-check-c --privsep 1 --expire $(( $(date +%s) + 91 * 86400 )))"
EOF
)
for k in no_expiry no_privsep too_long; do
  v=$(printf '%s\n' "$policy" | sed -n "s/^$k=//p")
  record "policy.$k" refused "${v:-no answer}"
done

# Expiry (token-rotation card): the daily watch is running, and every kit token has more
# than its warning window (14 days) left. Below that: run the rotate-tokens stage.
exp=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" "${sudo}bash -s" 2>/dev/null <<'EOF'
echo "watch=$(systemctl is-active cloud-ref-token-expiry.timer)"
/usr/local/sbin/cloud-ref-token-expiry 2>/dev/null
EOF
)
record expiry.watch_timer active "$(printf '%s\n' "$exp" | sed -n 's/^watch=//p')"
for u in $(printf '%s\n' $users | sed 's/@pve$//'); do
  line=$(printf '%s\n' "$exp" | grep "^token=$u@pve!")
  d=$(printf '%s\n' "$line" | sed -n 's/.* days=\([-0-9]*\).*/\1/p')
  echo "        $u: ${d:-?} days left"
  record "expiry.${u#tofu-}" ok "$(printf '%s\n' "$line" | sed -n 's/.* state=//p')"
done

printf '{"test":"tokens-boundary","site":"%s","target":"%s","timestamp":"%s","checks":[%s],"pass":%s}\n' \
  "$site" "$host_ip" "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
