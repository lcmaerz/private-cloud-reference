#!/usr/bin/env bash
# pbs-operator.sh: the operator's PBS UI login (card pbs-token-rotation).
#
#   lab/workstation/pbs-operator.sh              run the pbs-operator stage; move a newly
#                                                generated password into the Keychain
#   lab/workstation/pbs-operator.sh --password   copy the password to the clipboard
#
# operator@pbs (Admin on /) logs in at https://10.90.252.20:8007, reached over wg-oob only.
# The password is generated on pve-site-b and set on pbs-b by the stage; this script moves it
# into the login Keychain (cloud-ref-pbs / operator) through `security -i` on stdin, proves
# the read-back, then deletes the host copy. Enrol TOTP in the UI on first login.
# Bash 3.2.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
service=cloud-ref-pbs
account=operator

if [ "${1:-}" = --password ]; then
  security find-generic-password -s "$service" -a "$account" -w | tr -d '\n' | pbcopy
  echo "==> password copied (user operator, realm Proxmox Backup authentication server)"
  exit 0
fi

"$repo/lab/push-stage.sh" site-b pbs-operator
t=$SITE_B_SSH; s="sudo -n "; [ "${t%@*}" = root ] && s=""
f=/root/cloud-ref/pbs/operator.password
if ssh -o BatchMode=yes "$t" "${s}test -s $f" 2>/dev/null; then
  ssh -o BatchMode=yes "$t" "${s}cat $f" 2>/dev/null | CR_SVC="$service" CR_ACC="$account" python3 -I -c '
import os, subprocess, sys
v = sys.stdin.read().strip()
if not v: sys.exit("empty password")
svc, acc = os.environ["CR_SVC"], os.environ["CR_ACC"]
cmd = "add-generic-password -U -s %s -a \"%s\" -l \"cloud-ref PBS operator\" -w \"%s\"\n" % (svc, acc, v)
subprocess.run(["security", "-i"], input=cmd, capture_output=True, text=True)
back = subprocess.run(["security", "find-generic-password", "-s", svc, "-a", acc, "-w"], capture_output=True, text=True).stdout.strip()
sys.exit(0 if back == v else "Keychain read-back failed")'
  ssh -o BatchMode=yes "$t" "${s}rm -f $f"
  echo "==> password in the Keychain ($service / $account), host copy deleted"
else
  echo "==> no new password pending (unchanged login)"
fi
