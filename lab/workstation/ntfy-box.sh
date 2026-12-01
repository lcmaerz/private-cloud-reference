#!/usr/bin/env bash
# ntfy-box.sh: the self-hosted paging server on a third box (card ntfy-selfhost).
#
#   lab/workstation/ntfy-box.sh              set up / converge the box (idempotent)
#   lab/workstation/ntfy-box.sh --phone      copy the phone user's password to the clipboard
#   lab/workstation/ntfy-box.sh --rotate-cert  new self-signed certificate without a paging gap
#
# Box (NTFY_SSH in .env, Debian 13, reached over the operator's tailnet): Debian's ntfy package
# (no third-party repository), installed with service starts blocked. Two listeners:
#   - http  on the box's tailnet address :2586 for the operator's phone (tailnet-encrypted);
#   - https on :8443 with a self-signed certificate (CN cloud-ref-ntfy) for obs-core-b, which
#     pins it; ufw admits 8443/tcp from SITE_B_PUBLIC_IP only (one rule).
# Access control: deny-all; topic cloud-ref-alerts; user pager (read-write: publishes, and the
# paging probe reads its round trip back) with a token, user phone (read-only) with a password.
# Secrets are generated on the box and go straight into the login Keychain (cloud-ref-ntfy /
# pager-token, phone-password) through `security -i` on stdin: never argv, never on screen.
# The certificate's public part goes to lab/workstation/ntfy/ca.crt (gitignored) for obs.yml.
# Bash 3.2.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
: "${NTFY_SSH:?set NTFY_SSH in .env}" "${SITE_B_PUBLIC_IP:?set SITE_B_PUBLIC_IP in .env}"
service=cloud-ref-ntfy
topic=cloud-ref-alerts

if [ "${1:-}" = --phone ]; then
  security find-generic-password -s "$service" -a phone-password -w | tr -d '\n' | pbcopy
  echo "==> phone password copied (user: phone, server: http://<box tailnet name>:2586, topic: $topic)"
  exit 0
fi

box() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$NTFY_SSH" "sudo -n bash -s" ; }

# --rotate-cert (card ntfy-cert-renew): replace the box's self-signed certificate without a gap
# in paging. 1. a new key and certificate are made on the box (the key never leaves it) but not
# served; obs-core-b pins old + new. 2. the box serves the new one; obs-core-b proves a real
# round trip through it (else the box goes back to the old one). 3. obs-core-b pins only the new
# one and proves it again; the old key is deleted. Alert NtfyCertExpiring warns 60 days ahead.
if [ "${1:-}" = --rotate-cert ]; then
  d=lab/workstation/ntfy; pin=$d/ca.crt; log=$d/rotate.log; mkdir -p "$d"
  pin_obs() { ansible-playbook playbooks/obs.yml --tags ntfy-pin -l obs-core-b >"$log" 2>&1 || { tail -20 "$log"; return 1; }; }
  served_ok() { # obs-core-b: a real round trip (publish + read back) over the pinned bundle
    ansible obs-core-b -b -m ansible.builtin.shell -a '/usr/local/sbin/cloud-ref-paging-probe --round-trip' -o 2>/dev/null | grep -q 'round trip ok'; }
  fpr() { openssl x509 -in "$1" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d : | cut -c1-16; }
  echo "==> 1. new key and certificate on the box (not served yet); obs-core-b pins old + new"
  out=$(box <<'BOX'
set -eu
cd /etc/ntfy
if [ ! -s tls.next.key ]; then
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1095 \
    -subj /CN=cloud-ref-ntfy -addext subjectAltName=DNS:cloud-ref-ntfy -keyout tls.next.key -out tls.next.crt 2>/dev/null
  chown root:_ntfy tls.next.key tls.next.crt; chmod 0640 tls.next.key; chmod 0644 tls.next.crt
fi
echo "CUR $(base64 -w0 tls.crt)"
echo "NEXT $(base64 -w0 tls.next.crt)"
BOX
)
  printf '%s\n' "$out" | sed -n 's/^CUR //p' | base64 -d > "$d/cur.crt"
  printf '%s\n' "$out" | sed -n 's/^NEXT //p' | base64 -d > "$d/next.crt"
  [ -s "$d/cur.crt" ] && [ -s "$d/next.crt" ] || { echo "no certificates from the box" >&2; exit 1; }
  echo "    served $(fpr "$d/cur.crt") -> new $(fpr "$d/next.crt") ($(openssl x509 -in "$d/next.crt" -noout -enddate | cut -d= -f2))"
  cat "$d/cur.crt" "$d/next.crt" > "$pin.new"; mv -f "$pin.new" "$pin"
  pin_obs; echo "    obs-core-b pins both; health over the pin ok"

  echo "==> 2. the box serves the new certificate"
  box <<'BOX' | sed 's/^/    /'
set -eu
cd /etc/ntfy
cp -p tls.key tls.prev.key; cp -p tls.crt tls.prev.crt
mv -f tls.next.key tls.key; mv -f tls.next.crt tls.crt
systemctl restart ntfy
for i in $(seq 1 20); do curl -fsk https://127.0.0.1:8443/v1/health >/dev/null 2>&1 && break; sleep 1; done
echo "box serves $(echo | openssl s_client -connect 127.0.0.1:8443 -servername cloud-ref-ntfy 2>/dev/null | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2 | tr -d : | cut -c1-16)"
BOX
  if ! served_ok; then
    echo "    round trip from obs-core-b FAILED: the box goes back to the old certificate" >&2
    box <<'BOX' >/dev/null
cd /etc/ntfy && mv -f tls.key tls.next.key && mv -f tls.crt tls.next.crt && mv -f tls.prev.key tls.key && mv -f tls.prev.crt tls.crt && systemctl restart ntfy
BOX
    exit 1
  fi
  echo "    obs-core-b: round trip through the new certificate ok"

  echo "==> 3. obs-core-b pins only the new certificate; the old key goes"
  cp "$d/next.crt" "$pin.new"; mv -f "$pin.new" "$pin"
  pin_obs
  served_ok || { echo "    round trip with the new pin only FAILED (the old key is still on the box as tls.prev.*)" >&2; exit 1; }
  box <<'BOX'
rm -f /etc/ntfy/tls.prev.key /etc/ntfy/tls.prev.crt
BOX
  rm -f "$d/cur.crt" "$d/next.crt"
  echo "    round trip ok; pinned $(fpr "$pin"), valid until $(openssl x509 -in "$pin" -noout -enddate | cut -d= -f2)"
  echo "==> rotated"
  exit 0
fi
store() { # account (value on stdin)
  CR_ACC="$1" CR_SVC="$service" python3 -I -c '
import os, subprocess, sys
v = sys.stdin.read().strip()
if not v: sys.exit("empty secret")
acc, svc = os.environ["CR_ACC"], os.environ["CR_SVC"]
cmd = "add-generic-password -U -s %s -a \"%s\" -l \"cloud-ref ntfy %s\" -w \"%s\"\n" % (svc, acc, acc, v)
subprocess.run(["security", "-i"], input=cmd, capture_output=True, text=True)
back = subprocess.run(["security", "find-generic-password", "-s", svc, "-a", acc, "-w"], capture_output=True, text=True).stdout.strip()
sys.exit(0 if back == v else "Keychain read-back failed")'
}

remote() { # the box-side script (settings expanded here, \$ runs on the box)
cat <<BOX
set -eu
export DEBIAN_FRONTEND=noninteractive
ts=\$(tailscale ip -4 | head -1)
[ -n "\$ts" ] || { echo "no tailnet address" >&2; exit 1; }
if ! dpkg-query -W -f='\${Status}' ntfy 2>/dev/null | grep -q 'install ok installed'; then
  [ -e /usr/sbin/policy-rc.d ] && { echo "policy-rc.d exists already" >&2; exit 1; }
  printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d; chmod 0755 /usr/sbin/policy-rc.d
  apt-get install -y -q --no-install-recommends ntfy >/dev/null || { rm -f /usr/sbin/policy-rc.d; exit 1; }
  rm -f /usr/sbin/policy-rc.d
  echo "installed ntfy (not started)"
fi
install -d -m 0750 -o root -g _ntfy /etc/ntfy
if [ ! -s /etc/ntfy/tls.key ]; then
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1095 \
    -subj /CN=cloud-ref-ntfy -addext subjectAltName=DNS:cloud-ref-ntfy \
    -keyout /etc/ntfy/tls.key -out /etc/ntfy/tls.crt 2>/dev/null
  chown root:_ntfy /etc/ntfy/tls.key /etc/ntfy/tls.crt; chmod 0640 /etc/ntfy/tls.key; chmod 0644 /etc/ntfy/tls.crt
  echo "self-signed certificate (3 years)"
fi
cat > /etc/ntfy/server.yml.new <<YML
# Managed by lab/workstation/ntfy-box.sh (card ntfy-selfhost). Paging for cloud-ref only.
base-url: "http://\$ts:2586"
listen-http: "\$ts:2586"
listen-https: ":8443"
key-file: /etc/ntfy/tls.key
cert-file: /etc/ntfy/tls.crt
cache-file: /var/cache/ntfy/cache.db
cache-duration: 72h
auth-file: /var/lib/ntfy/user.db
auth-default-access: deny-all
enable-signup: false
enable-login: false
web-root: disable
YML
chown root:_ntfy /etc/ntfy/server.yml.new; chmod 0640 /etc/ntfy/server.yml.new
changed=0
cmp -s /etc/ntfy/server.yml.new /etc/ntfy/server.yml 2>/dev/null && rm -f /etc/ntfy/server.yml.new || { mv -f /etc/ntfy/server.yml.new /etc/ntfy/server.yml; changed=1; echo "server.yml"; }
install -d -m 0750 -o _ntfy -g _ntfy /var/cache/ntfy /var/lib/ntfy
install -d -m 0755 /etc/systemd/system/ntfy.service.d
printf '[Unit]\nAfter=tailscaled.service network-online.target\nWants=tailscaled.service network-online.target\n[Service]\nRestart=always\nRestartSec=10\n' > /etc/systemd/system/ntfy.service.d/cloud-ref.conf
systemctl daemon-reload
systemctl enable ntfy >/dev/null 2>&1
if [ \$changed = 1 ] || ! systemctl is-active --quiet ntfy; then systemctl restart ntfy; fi
for i in \$(seq 1 20); do curl -fsk https://127.0.0.1:8443/v1/health >/dev/null 2>&1 && break; sleep 1; done
# Users and ACL (auth-file, deny-all): created once; passwords and tokens only to stdout markers.
if ! ntfy user list 2>&1 | grep -q '^user pager'; then
  p=\$(openssl rand -base64 30 | tr -d '/+=\n'); NTFY_PASSWORD="\$p" ntfy user add pager >/dev/null 2>&1; p=
  ntfy access pager $topic rw >/dev/null 2>&1
  t=\$(ntfy token add pager 2>&1 | grep -oE 'tk_[a-z0-9]+' | head -1)
  echo "SECRET pager-token \$t"; t=
fi
if ! ntfy user list 2>&1 | grep -q '^user phone'; then
  p=\$(openssl rand -base64 18 | tr -d '/+=\n'); NTFY_PASSWORD="\$p" ntfy user add phone >/dev/null 2>&1
  ntfy access phone $topic ro >/dev/null 2>&1
  echo "SECRET phone-password \$p"; p=
fi
# The CLI ran as root: the service user (_ntfy, Debian's package) must own its databases.
chown -R _ntfy:_ntfy /var/lib/ntfy /var/cache/ntfy
# One ufw rule: publishes from Site B's public address only (tailscale0 is open already).
ufw status | grep -qE "^8443/tcp +ALLOW +$SITE_B_PUBLIC_IP" || { ufw allow proto tcp from $SITE_B_PUBLIC_IP to any port 8443 comment 'cloud-ref: obs-core-b publishes (via Site B)' >/dev/null; echo "ufw: 8443/tcp from Site B"; }
echo "CERT \$(base64 -w0 /etc/ntfy/tls.crt)"
echo "STATE ntfy=\$(systemctl is-active ntfy) listen=\$(ss -Hltn '( sport = :2586 or sport = :8443 )' | awk '{print \$4}' | sort | tr '\n' ' ')"
BOX
}

echo "==> ntfy on $NTFY_SSH"
out=$(remote | box)
# Secrets into the Keychain, never on screen; the certificate for obs.yml; only the state shown.
printf '%s\n' "$out" | sed -n 's/^SECRET pager-token //p' | { read -r v || true; [ -z "${v:-}" ] || { printf '%s' "$v" | store pager-token && echo "    stored $service / pager-token"; }; }
printf '%s\n' "$out" | sed -n 's/^SECRET phone-password //p' | { read -r v || true; [ -z "${v:-}" ] || { printf '%s' "$v" | store phone-password && echo "    stored $service / phone-password"; }; }
mkdir -p lab/workstation/ntfy
printf '%s\n' "$out" | sed -n 's/^CERT //p' | base64 -d > lab/workstation/ntfy/ca.crt
printf '%s\n' "$out" | grep -v -E '^(SECRET|CERT) ' | sed 's/^/    /'
for a in pager-token phone-password; do
  security find-generic-password -s "$service" -a "$a" >/dev/null 2>&1 || { echo "missing Keychain item $service / $a (users exist on the box without it: remove them there to regenerate)"; exit 1; }
done
openssl x509 -in lab/workstation/ntfy/ca.crt -noout -subject -enddate | sed 's/^/    /'
