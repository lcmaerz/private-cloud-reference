#!/usr/bin/env bash
# grafana.sh: open Grafana on obs-core-b for the operator (card obs-metrics).
#
#   lab/workstation/grafana.sh            tunnel http://localhost:3000 -> obs-core-b 127.0.0.1:3000
#   lab/workstation/grafana.sh --password copy the admin password to the clipboard
#
# Grafana listens on obs-core-b's loopback only: no new listener, no firewall rule, no browser
# certificate. The tunnel is plain SSH over wg0 through edge-gw-b (the inventory's jump, bound
# to 10.90.254.10). On first use the admin password (generated on obs-core-b by obs.yml) is
# moved into the Keychain (cloud-ref-grafana / admin) through `security -i` on stdin; it never
# appears in argv or on screen. Bash 3.2.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
service=cloud-ref-grafana
account="admin"
port=${GRAFANA_LOCAL_PORT:-3000}

if ! security find-generic-password -s "$service" -a "$account" >/dev/null 2>&1; then
  echo "==> Moving the Grafana admin password into the Keychain"
  # JSON callback: the default (YAML) callback would print the file's content on the terminal.
  ANSIBLE_LOAD_CALLBACK_PLUGINS=1 ANSIBLE_STDOUT_CALLBACK=json \
    ansible obs-core-b -b -m ansible.builtin.slurp -a src=/etc/grafana/cloud-ref-admin.pw 2>/dev/null \
    | CR_SVC="$service" CR_ACC="$account" python3 -I -c '
import base64, json, os, subprocess, sys
try:
    d = json.load(sys.stdin)["plays"][0]["tasks"][0]["hosts"]["obs-core-b"]
    pw = base64.b64decode(d["content"]).decode().strip()
except Exception as e:
    sys.exit("could not read the password from obs-core-b (%s)" % type(e).__name__)
if not pw: sys.exit("empty password")
svc, acc = os.environ["CR_SVC"], os.environ["CR_ACC"]
cmd = "add-generic-password -U -s %s -a \"%s\" -l \"cloud-ref Grafana admin\" -w \"%s\"\n" % (svc, acc, pw)
subprocess.run(["security", "-i"], input=cmd, capture_output=True, text=True)
cmd = None
back = subprocess.run(["security", "find-generic-password", "-s", svc, "-a", acc, "-w"], capture_output=True, text=True).stdout.strip()
sys.exit(0 if back == pw else "Keychain read-back failed")'
fi

if [ "${1:-}" = --password ]; then
  security find-generic-password -s "$service" -a "$account" -w | tr -d '\n' | pbcopy
  echo "==> Grafana admin password copied to the clipboard (user: admin)"
  exit 0
fi

target=$(ansible-inventory --host obs-core-b 2>/dev/null | python3 -I -c '
import json, sys; d = json.load(sys.stdin)
print(d["ansible_user"] + "@" + d["ansible_host"]); print(d.get("ansible_ssh_common_args", ""))')
dest=$(printf '%s\n' "$target" | sed -n 1p)
proxy=$(printf '%s\n' "$target" | sed -n 2p | sed -n 's/^-o ProxyCommand="\(.*\)"$/\1/p')
[ -n "$proxy" ] || { echo "no ProxyCommand for obs-core-b in the inventory"; exit 1; }
echo "==> Grafana: http://localhost:$port/  (user admin; password: $0 --password)"
echo "    Ctrl-C closes the tunnel."
exec ssh -N -o ExitOnForwardFailure=yes -o ProxyCommand="$proxy" -L "127.0.0.1:$port:127.0.0.1:3000" "$dest"
