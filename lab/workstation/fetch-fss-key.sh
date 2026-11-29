#!/usr/bin/env bash
# fetch-fss-key.sh: move a PVE host's Forward Secure Sealing verification key off the host.
#
#   lab/workstation/fetch-fss-key.sh site-a|site-b
#
# The audit-upload stage seals the host's own journal (F-34) and leaves the verification key
# in /root/cloud-ref/fss/host.verify (0600). This stores it in the login Keychain (service
# cloud-ref-fss, account <site>/host),
# checks the Keychain returns exactly that key, then deletes the host copy. The key is
# passed to `security -i` on stdin: never in argv, never on screen. Keep an offline copy
# too: with it anyone can check that host's sealed journal; without it nobody can.
# Read it back:  security find-generic-password -s cloud-ref-fss -a site-a/host -w
# Bash 3.2.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
case "${1:-}" in
  site-a|site-b) site=$1 ;;
  *) echo "usage: $0 site-a|site-b" >&2; exit 2 ;;
esac
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
case "$site" in site-a) target=${SITE_A_SSH:-} ;; *) target=${SITE_B_SSH:-} ;; esac
[ -n "$target" ] || { echo "set the SSH target for $site in .env" >&2; exit 1; }

python3 -I - "$target" "$site" <<'PY'
import re, subprocess, sys
target, site = sys.argv[1], sys.argv[2]
sudo = "" if target.split("@")[0] == "root" else "sudo -n "
ssh = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", target]
remote = "/root/cloud-ref/fss/host.verify"
service, account = "cloud-ref-fss", site + "/host"
r = subprocess.run(ssh + [sudo + "cat " + remote + " 2>/dev/null"], capture_output=True, text=True)
if r.returncode != 0:
    have = subprocess.run(["security", "find-generic-password", "-s", service, "-a", account], capture_output=True).returncode == 0
    print("  %s FSS key: %s" % (site, "already in Keychain" if have else "no pending key on the host, not in Keychain"))
    sys.exit(0 if have else 1)
key = r.stdout.strip()
if not re.match(r"^[0-9a-f]+(-[0-9a-f]+)*/[0-9a-f]+-[0-9a-f]+$", key):
    print("  FAIL: host file does not hold an FSS verification key; left in place")
    sys.exit(1)
cmd = 'add-generic-password -U -s %s -a "%s" -l "cloud-ref FSS verification key %s" -w "%s"\n' % (service, account, account, key)
subprocess.run(["security", "-i"], input=cmd, capture_output=True, text=True)
cmd = None
back = subprocess.run(["security", "find-generic-password", "-s", service, "-a", account, "-w"],
                      capture_output=True, text=True).stdout.strip()
ok = back == key
key = back = None
if not ok:
    print("  FAIL: Keychain does not return the key; host copy kept")
    sys.exit(1)
subprocess.run(ssh + [sudo + "rm -f " + remote], check=True)
print("  %s FSS verification key stored in Keychain (%s / %s), host copy deleted" % (site, service, account))
PY
