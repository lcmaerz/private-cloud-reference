#!/usr/bin/env bash
# desec-token.sh: the deSEC API token for the ingress names (card dmz-ingress).
#
#   lab/workstation/desec-token.sh
#
# Asks (hidden input) for the token and stores it in the login Keychain (cloud-ref-desec / token)
# through `security -i` on stdin: never argv, never on screen. The token should carry deSEC token
# policies limited to the ingress records (TXT _acme-challenge.<name>, A <name> under
# INGRESS_DOMAIN in .env). Verifies that it authenticates and sees the parent zone.
# Bash 3.2.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
: "${INGRESS_ZONE:?set INGRESS_ZONE in .env}"
printf 'deSEC token: '; IFS= read -r -s tok; echo
CR_VAL="$tok" python3 -I -c '
import os, subprocess, sys
v = os.environ["CR_VAL"]
cmd = "add-generic-password -U -s cloud-ref-desec -a token -l \"cloud-ref deSEC token\" -w \"%s\"\n" % v
subprocess.run(["security", "-i"], input=cmd, capture_output=True, text=True)
back = subprocess.run(["security", "find-generic-password", "-s", "cloud-ref-desec", "-a", "token", "-w"], capture_output=True, text=True).stdout.strip()
sys.exit(0 if back == v else "Keychain read-back failed")'
tok=""
security find-generic-password -s cloud-ref-desec -a token -w | CR_ZONE="$INGRESS_ZONE" python3 -I -c '
import json, os, sys, urllib.request
t = sys.stdin.read().strip(); z = os.environ["CR_ZONE"]
r = urllib.request.urlopen(urllib.request.Request("https://desec.io/api/v1/domains/", headers={"Authorization": "Token " + t}), timeout=15)
names = [d["name"] for d in json.load(r)]
print("==> token stored; zone %s %s" % (z, "visible" if z in names else "NOT visible"))
sys.exit(0 if z in names else 1)'
