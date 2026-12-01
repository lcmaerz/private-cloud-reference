#!/usr/bin/env bash
# template-check.sh: active check of the template stage.
#
#   lab/verify/template-check.sh site-a
#
# On the host: the template is a template, CPU type matches the host level (ASM-01), its
# description records the signed source image, and it is in cloud-ref-templates. Through the
# API: tenant and platform tokens can read it (clone source) but not change it; the probe
# token cannot see it. The write attempt carries a wrong digest, so even if the permission
# check failed open, PVE would refuse to apply it.
# Writes evidence/template-<site>-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)

case "${1:-}" in
  site-a) host_ip=10.90.253.1; vmid=${TEMPLATE_VMID:-8190} ;;
  site-b) host_ip=10.90.253.2; vmid=${TEMPLATE_VMID:-8290} ;;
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

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$repo/evidence"
out="$repo/evidence/template-$site-$stamp.json"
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

echo "==> template check for $site ($host_ip, VMID $vmid)"
node=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" 'hostname -s' 2>/dev/null)
# shellcheck disable=SC2087 # expanded here on purpose; the escaped \$ parts run on the host
host=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$target" "${sudo}bash -s" 2>/dev/null <<EOF
c=\$(qm config $vmid 2>/dev/null)
echo "template=\$(printf '%s\n' "\$c" | sed -n 's/^template: //p')"
echo "name=\$(printf '%s\n' "\$c" | sed -n 's/^name: //p')"
echo "cpu=\$(printf '%s\n' "\$c" | sed -n 's/^cpu: //p')"
if /lib64/ld-linux-x86-64.so.2 --help 2>/dev/null | grep -q 'x86-64-v3 (supported'; then echo want_cpu=x86-64-v3; else echo want_cpu=x86-64-v2-AES; fi
echo "signed_source=\$(printf '%s\n' "\$c" | grep -q 'CHECKSUM signed by EE6DB7B98F5BF5EDD9DA0DE5DEE5C11CC2A1E572' && echo yes || echo no)"
echo "cloudinit=\$(printf '%s\n' "\$c" | grep -qE '^ide2: .*cloudinit' && echo yes || echo no)"
echo "nic=\$(printf '%s\n' "\$c" | grep -qE '^net[0-9]+:' && echo yes || echo no)"
echo "pool=\$(pvesh get /pools/cloud-ref-templates --output-format json 2>/dev/null | grep -q '"vmid":$vmid' && echo yes || echo no)"
EOF
)
val() { printf '%s\n' "$host" | sed -n "s/^$1=//p"; }
record host.is_template 1 "$(val template)"
record host.name tmpl-almalinux-10 "$(val name)"
record host.cpu_matches_host_level "$(val want_cpu)" "$(val cpu)"
record host.signed_source_recorded yes "$(val signed_source)"
record host.cloudinit_drive yes "$(val cloudinit)"
record host.no_nic no "$(val nic)"
record host.in_templates_pool yes "$(val pool)"

cfg="/nodes/$node/qemu/$vmid/config"
users="tofu-tenant@pve tofu-platform@pve tofu-probe@pve"
[ "$site" = site-a ] && users="tofu-tenant@pve tofu-tenant-b@pve tofu-platform@pve tofu-probe@pve"
for user in $users; do
  short=${user%@pve}
  short=${short#tofu-}
  if ! use_token "$user"; then
    record "$short.keychain" present missing
    continue
  fi
  read_code=$(curl -sk --max-time 8 -o /dev/null -w '%{http_code}' -H @"$hdr" "$api$cfg")
  write_code=$(curl -sk --max-time 8 -o /dev/null -w '%{http_code}' -X PUT -H @"$hdr" \
    --data-urlencode 'description=template-check write probe' \
    --data-urlencode 'digest=0000000000000000000000000000000000000000' "$api$cfg")
  if [ "$short" = probe ]; then
    record probe.read 403 "$read_code"
  else
    record "$short.read" 200 "$read_code"
  fi
  record "$short.write" 403 "$write_code"
done
: > "$hdr"

printf '{"test":"template","site":"%s","target":"%s","vmid":%s,"timestamp":"%s","checks":[%s],"pass":%s}\n' \
  "$site" "$host_ip" "$vmid" "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
