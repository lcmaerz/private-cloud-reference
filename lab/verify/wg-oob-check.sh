#!/usr/bin/env bash
# wg-oob-check.sh: prove the Plane 1 tunnel works end to end, from the operator workstation.
#
#   lab/verify/wg-oob-check.sh site-a
#
# Passes only when the PVE API answers and SSH works on the tunnel address
# (10.90.253.1 for site A, 10.90.253.2 for site B). That address is routed only
# through wg-oob, so success there proves the tunnel, not the Tailscale path.
# Writes evidence/wg-oob-<site>-<timestamp>.json at the repo root.
# Written for bash 3.2 so it runs on stock macOS.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)

case "${1:-}" in
  site-a) host_ip=10.90.253.1 ;;
  site-b) host_ip=10.90.253.2 ;;
  *) echo "usage: $0 site-a|site-b" >&2; exit 2 ;;
esac
site=$1

if [ -f "$repo/.env" ]; then
  set -a
  # shellcheck source=/dev/null
  . "$repo/.env"
  set +a
fi
case "$site" in
  site-a) ssh_target=${SITE_A_SSH:-} ;;
  *) ssh_target=${SITE_B_SSH:-} ;;
esac
# Same login as on the existing SSH path, pointed at the tunnel address.
ssh_user=${ssh_target%@*}
[ "$ssh_user" = "$ssh_target" ] && ssh_user=root

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$repo/evidence"
out="$repo/evidence/wg-oob-$site-$stamp.json"

json_escape() { printf '%s' "$1" | tr -d '\r' | tr '\n' ' ' | sed 's/\\/\\\\/g; s/"/\\"/g'; }

checks=""
all_pass=true
record() { # name expected actual pass
  [ -n "$checks" ] && checks="$checks,"
  checks="$checks{\"name\":\"$1\",\"expected\":\"$(json_escape "$2")\",\"actual\":\"$(json_escape "$3")\",\"pass\":$4}"
  if [ "$4" = true ]; then
    printf '  PASS  %s\n' "$1"
  else
    printf '  FAIL  %s (expected %s, got %s)\n' "$1" "$2" "$3"
    all_pass=false
  fi
}

echo "==> wg-oob check for $site ($host_ip)"

# 1. PVE API on the tunnel address.
code=$(curl -sk --max-time 5 -o /dev/null -w '%{http_code}' "https://$host_ip:8006/" 2>/dev/null)
[ -z "$code" ] && code=000
if [ "$code" = "200" ]; then record api_8006 200 "$code" true; else record api_8006 200 "$code" false; fi

# 2. SSH on the tunnel address, answered by a PVE 9 host.
# stdout only: on first contact ssh writes "Permanently added ..." to stderr, which must
# not be mistaken for the answer. stderr is kept as the failure detail.
ssh_err=$(mktemp)
ver=$(ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
  "$ssh_user@$host_ip" 'pveversion' 2>"$ssh_err" | head -n 1)
err=$(grep -v '^Warning: Permanently added' "$ssh_err" | head -n 1)
rm -f "$ssh_err"
case "$ver" in
  pve-manager/9.*) record ssh_22 "pve-manager/9.x" "$ver" true ;;
  *) record ssh_22 "pve-manager/9.x" "${ver:-${err:-no answer}}" false ;;
esac

printf '{"test":"wg-oob-connect","site":"%s","target":"%s","timestamp":"%s","checks":[%s],"pass":%s}\n' \
  "$site" "$host_ip" "$ts" "$checks" "$all_pass" > "$out"

echo "    evidence: $out"
if [ "$all_pass" = true ]; then
  echo "==> PASS"
  exit 0
fi
echo "==> FAIL"
exit 1
