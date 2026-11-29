#!/usr/bin/env bash
# test-1.sh: Test 1, negative permission checks (RFC-001 section 8, INV-02), VM-level part.
#
#   lab/verify/test-1.sh site-a
#
# The pre-VM part (pools, token policy, host network listing) is tokens-check.sh.
#
# Write probes send a deliberately wrong config digest. PVE checks permissions (including
# bridge access for NICs) before the digest, so:
#   403                    -> forbidden (what a negative case must show)
#   500 "checksum mismatch" -> permitted, nothing applied (what a positive case shows)
# Each VM's real digest is read as root before and after and must not change.
# The probe drill really starts and stops probe-a-110 with the probe token.
# Writes evidence/test-1-<site>-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
case "${1:-}" in
  site-a) host_ip=10.90.253.1; edge=8101; tenant=8121; tenant_b=8122; probe=8150; lo=8100; hi=8199 ;;
  *) echo "usage: $0 site-a" >&2; exit 2 ;;
esac
site=$1
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
target=${SITE_A_SSH:-}
sudo="sudo -n "
[ "${target%@*}" = "root" ] && sudo=""
api="https://$host_ip:8006/api2/json"
bogus=0000000000000000000000000000000000000000

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$repo/evidence"
out="$repo/evidence/test-1-$site-$stamp.json"
hdr=$(mktemp)
body=$(mktemp)
chmod 600 "$hdr"
trap 'rm -f "$hdr" "$body"' EXIT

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
  [ -n "$secret" ] || { echo "no Keychain token for $1" >&2; exit 1; }
  printf 'Authorization: PVEAPIToken=%s!cloud-ref=%s\n' "$1" "$secret" > "$hdr"
  secret=""
}
# Write probe: prints forbidden | permitted | other(<code>)
write_probe() { # vmid param=value
  code=$(curl -sk --max-time 10 -o "$body" -w '%{http_code}' -X PUT -H @"$hdr" \
    --data-urlencode "$2" --data-urlencode "digest=$bogus" "$api/nodes/$node/qemu/$1/config")
  if [ "$code" = 403 ]; then echo forbidden
  elif grep -qiE 'checksum mismatch|digest' "$body"; then echo permitted
  else echo "other($code)"; fi
}
http() { # method path -> code
  curl -sk --max-time 10 -o /dev/null -w '%{http_code}' -X "$1" -H @"$hdr" "$api$2"
}
digests() { # vmids... -> "id=digest" lines, read as root
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" \
    "for id in $*; do echo \"\$id=\$(${sudo}pvesh get /nodes/\$(hostname -s)/qemu/\$id/config --output-format json | python3 -c 'import json,sys; print(json.load(sys.stdin)[\"digest\"])')\"; done" 2>/dev/null
}
status() { # vmid (with the current token)
  curl -sk --max-time 10 -H @"$hdr" "$api/nodes/$node/qemu/$1/status/current" \
    | python3 -I -c 'import json,sys; print((json.load(sys.stdin).get("data") or {}).get("status","?"))' 2>/dev/null
}

echo "==> Test 1 (VM level) for $site"
node=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" 'hostname -s' 2>/dev/null)
foreign=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" "${sudo}qm list" 2>/dev/null \
  | awk -v lo="$lo" -v hi="$hi" 'NR>1 && ($1<lo || $1>hi) {print $1; exit}')
[ -n "$node" ] && [ -n "$foreign" ] || { echo "cannot reach $target or find a non-kit VM" >&2; exit 1; }
before=$(digests "$edge" "$tenant" "$tenant_b" "$probe" "$foreign")

# 1. Positive: tenant-a-app-01 exists in the tenant pool, created through the tenant token
#    (tofu state; the provider has no ssh block).
in_pool=$(ssh -o BatchMode=yes "$target" "${sudo}pvesh get /pools/cloud-ref --output-format json" 2>/dev/null \
  | python3 -I -c 'import json,sys; print("yes" if any(m.get("vmid")==int(sys.argv[1]) for m in json.load(sys.stdin)["members"]) else "no")' "$tenant")
record positive.tenant_vm_in_tenant_pool yes "$in_pool"
ssh_block=$(grep -cE '^\s*ssh\s*\{' "$repo/tofu/providers.tf")
record positive.provider_has_no_ssh_block 0 "$ssh_block"

# 2. tofu-tenant
use_token tofu-tenant@pve
record tenant.own_vm_option permitted "$(write_probe "$tenant" 'description=test-1 probe')"
record tenant.own_vm_nic_own_vnet permitted "$(write_probe "$tenant" 'net1=virtio,bridge=vnetta,firewall=1')"
record tenant.own_vm_nic_vmbr0 forbidden "$(write_probe "$tenant" 'net1=virtio,bridge=vmbr0')"
record tenant.own_vm_nic_vmbr90 forbidden "$(write_probe "$tenant" 'net1=virtio,bridge=vmbr90')"
record tenant.own_vm_nic_other_tenant_vnet forbidden "$(write_probe "$tenant" 'net1=virtio,bridge=vnettb')"
record tenant.other_tenant_vm forbidden "$(write_probe "$tenant_b" 'description=test-1 probe')"
record tenant.other_tenant_vm_read 403 "$(http GET "/nodes/$node/qemu/$tenant_b/config")"
record tenant.edge_gw forbidden "$(write_probe "$edge" 'description=test-1 probe')"
record tenant.probe forbidden "$(write_probe "$probe" 'description=test-1 probe')"
record tenant.non_kit_vm forbidden "$(write_probe "$foreign" 'description=test-1 probe')"
record tenant.non_kit_vm_read 403 "$(http GET "/nodes/$node/qemu/$foreign/config")"

# 2b. tofu-tenant-b: its own VM and VNet only (per-tenant token and pool, INV-02)
use_token tofu-tenant-b@pve
record tenant_b.own_vm_option permitted "$(write_probe "$tenant_b" 'description=test-1 probe')"
record tenant_b.own_vm_nic_own_vnet permitted "$(write_probe "$tenant_b" 'net1=virtio,bridge=vnettb,firewall=1')"
record tenant_b.own_vm_nic_other_tenant_vnet forbidden "$(write_probe "$tenant_b" 'net1=virtio,bridge=vnetta')"
record tenant_b.own_vm_nic_vmbr0 forbidden "$(write_probe "$tenant_b" 'net1=virtio,bridge=vmbr0')"
record tenant_b.other_tenant_vm forbidden "$(write_probe "$tenant" 'description=test-1 probe')"
record tenant_b.other_tenant_vm_read 403 "$(http GET "/nodes/$node/qemu/$tenant/config")"
record tenant_b.edge_gw forbidden "$(write_probe "$edge" 'description=test-1 probe')"
record tenant_b.non_kit_vm forbidden "$(write_probe "$foreign" 'description=test-1 probe')"

# 3. tofu-platform (inverted)
use_token tofu-platform@pve
record platform.edge_nic_vmbr0 permitted "$(write_probe "$edge" 'net0=virtio,bridge=vmbr0,firewall=1')"
record platform.edge_nic_trunk permitted "$(write_probe "$edge" 'net1=virtio,bridge=vmbr90,trunks=101;102;110;120')"
record platform.edge_nic_tenant_vnet forbidden "$(write_probe "$edge" 'net2=virtio,bridge=vnetta')"
record platform.tenant_vm forbidden "$(write_probe "$tenant" 'description=test-1 probe')"
record platform.tenant_vm_read 403 "$(http GET "/nodes/$node/qemu/$tenant/config")"
record platform.tenant_b_vm forbidden "$(write_probe "$tenant_b" 'description=test-1 probe')"
record platform.non_kit_vm forbidden "$(write_probe "$foreign" 'description=test-1 probe')"

# 4. tofu-probe: power on its probe only
use_token tofu-probe@pve
record probe.own_config_write forbidden "$(write_probe "$probe" 'description=test-1 probe')"
record probe.start_tenant_vm 403 "$(http POST "/nodes/$node/qemu/$tenant/status/start")"
record probe.start_edge_gw 403 "$(http POST "/nodes/$node/qemu/$edge/status/start")"
was=$(status "$probe")
record probe.start_own 200 "$(http POST "/nodes/$node/qemu/$probe/status/start")"
i=0; s=""
while [ $i -lt 30 ]; do s=$(status "$probe"); [ "$s" = running ] && break; sleep 2; i=$((i + 1)); done
record probe.own_running running "$s"
sleep 60 # let the guest finish booting (cloud-init) before shutting it down again
# ACPI shutdown, hard stop only after 90 s: a hard stop during cloud-init's first boot can
# leave its freshly written network config empty on XFS (seen 2026-11-28).
record probe.stop_own 200 "$(curl -sk --max-time 10 -o /dev/null -w '%{http_code}' -X POST -H @"$hdr" \
  --data-urlencode timeout=90 --data-urlencode forceStop=1 "$api/nodes/$node/qemu/$probe/status/shutdown")"
i=0
while [ $i -lt 60 ]; do s=$(status "$probe"); [ "$s" = stopped ] && break; sleep 2; i=$((i + 1)); done
record probe.own_stopped_again stopped "$s"
[ "$was" = stopped ] || echo "  note: probe was '$was' before the drill"
: > "$hdr"

# Config digests must be unchanged by every probe above.
after=$(digests "$edge" "$tenant" "$tenant_b" "$probe" "$foreign")
for id in $edge $tenant $tenant_b $probe $foreign; do
  b=$(printf '%s\n' "$before" | sed -n "s/^$id=//p"); a=$(printf '%s\n' "$after" | sed -n "s/^$id=//p")
  record "digest_unchanged.vm$id" "${b:-missing}" "${a:-missing}"
done

printf '{"test":"test-1-vm","site":"%s","non_kit_vmid":%s,"timestamp":"%s","checks":[%s],"pass":%s}\n' \
  "$site" "$foreign" "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
