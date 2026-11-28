#!/usr/bin/env bash
# fetch-tokens.sh: move the tokens stage's API token secrets into the macOS login Keychain.
#
#   lab/workstation/fetch-tokens.sh site-a
#
# For each kit token with a pending secret in /root/cloud-ref/tokens/ on the host: read it
# over SSH, store it as a generic password (service cloud-ref-pve, account
# <site>/<user>!cloud-ref), check the item exists, then delete the host copy. The secret is
# passed to `security -i` on stdin, so it never appears in argv or on screen.
#
# Read one back (e.g. for OpenTofu):
#   security find-generic-password -s cloud-ref-pve -a 'site-a/tofu-tenant@pve!cloud-ref' -w
# Written for bash 3.2 so it runs on stock macOS.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)

case "${1:-}" in
  site-a|site-b) site=$1 ;;
  *) echo "usage: $0 site-a|site-b" >&2; exit 2 ;;
esac
[ -f "$repo/.env" ] || { echo "missing $repo/.env" >&2; exit 1; }
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
case "$site" in
  site-a) target=${SITE_A_SSH:-} ;;
  *) target=${SITE_B_SSH:-} ;;
esac
[ -n "$target" ] || { echo "set the SSH target for $site in .env" >&2; exit 1; }
command -v security >/dev/null 2>&1 || { echo "security(1) not found: macOS only" >&2; exit 1; }

python3 -I - "$target" "$site" <<'PY'
import re, subprocess, sys

target, site = sys.argv[1], sys.argv[2]
sudo = "" if target.split("@")[0] == "root" else "sudo -n "
service = "cloud-ref-pve"
token_re = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
ssh = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", target]
failed = False

for user in ("tofu-tenant@pve", "tofu-platform@pve", "tofu-probe@pve"):
    full = user + "!cloud-ref"
    account = site + "/" + full
    remote = "/root/cloud-ref/tokens/" + full + ".secret"
    r = subprocess.run(ssh + [sudo + "cat '" + remote + "' 2>/dev/null"], capture_output=True, text=True)
    if r.returncode != 0:
        have = subprocess.run(["security", "find-generic-password", "-s", service, "-a", account],
                              capture_output=True).returncode == 0
        print("  %-28s %s" % (full, "already in Keychain" if have else "no pending secret on host, not in Keychain"))
        failed = failed or not have
        continue
    secret = r.stdout.strip()
    if not token_re.match(secret):
        print("  %-28s FAIL: host file does not hold a token secret; left in place" % full)
        failed = True
        continue
    cmd = 'add-generic-password -U -s %s -a "%s" -l "cloud-ref PVE token %s" -w "%s"\n' % (
        service, account, account, secret)
    subprocess.run(["security", "-i"], input=cmd, capture_output=True, text=True)
    secret = cmd = None
    ok = subprocess.run(["security", "find-generic-password", "-s", service, "-a", account],
                        capture_output=True).returncode == 0
    if not ok:
        print("  %-28s FAIL: Keychain item not found after add; host copy kept" % full)
        failed = True
        continue
    subprocess.run(ssh + [sudo + "rm -f '" + remote + "'"], check=True)
    print("  %-28s stored in Keychain (%s), host copy deleted" % (full, account))

sys.exit(1 if failed else 0)
PY
