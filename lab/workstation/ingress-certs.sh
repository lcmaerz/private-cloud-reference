#!/usr/bin/env bash
# ingress-certs.sh: public certificates for the DMZ ingress (card dmz-ingress).
#
#   lab/workstation/ingress-certs.sh            records, CSRs, issue/renew what is due, deploy
#   lab/workstation/ingress-certs.sh --force    issue both certificates now
#   lab/workstation/ingress-certs.sh --check    days left per certificate (exit 1 below 21)
#
#  1. deSEC: A records app-a/app-b.<INGRESS_DOMAIN> -> edge-gw-a's WAN address if missing (token
#     from the Keychain cloud-ref-desec/token; scoped by deSEC token policies to these records and
#     their _acme-challenge TXT records). Existing records are left alone: where they point is
#     failover.sh's decision;
#  2. ingress.yml --tags csr: keys stay on the hosts (tenant A: app-a, C3; dmz-proxy-a: app-b;
#     dmz-proxy-b: app-b-site-b, its own key for the same name), CSRs come to
#     lab/workstation/ingress/csr/;
#  3. lego with the CSR, DNS-01 at deSEC, Let's Encrypt (ACME account in
#     ~/Library/Application Support/cloud-ref/acme, no contact address) for each certificate
#     with < 30 days left, a key that no longer matches, or --force;
#  4. ingress.yml deploys when anything changed (or the hosts lack the current certificate).
# The daily LaunchAgent cloud-ref.ingress-renew runs this (lab/evidence/install-schedule.sh).
# Bash 3.2.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
# Under launchd (cloud-ref.ingress-renew): the user's ssh-agent with the Keychain-held keys.
[ -n "${SSH_AUTH_SOCK:-}" ] || SSH_AUTH_SOCK=$(launchctl getenv SSH_AUTH_SOCK 2>/dev/null)
export SSH_AUTH_SOCK
/usr/bin/ssh-add --apple-load-keychain -q >/dev/null 2>&1 || true
: "${INGRESS_DOMAIN:?set INGRESS_DOMAIN in .env}"; : "${INGRESS_ZONE:?set INGRESS_ZONE in .env}"
: "${SITE_A_EDGE_WAN_ADDR:?set SITE_A_EDGE_WAN_ADDR in .env}"
wan=${SITE_A_EDGE_WAN_ADDR%/*}
d=lab/workstation/ingress; acme="$HOME/Library/Application Support/cloud-ref/acme"
mkdir -p "$d/csr" "$d/certs" "$acme"; chmod 700 "$acme"
mode=${1:-}
# Certificate ids (CSR file names); the public name is app-<a|b>.<INGRESS_DOMAIN>.
ids() { (cd "$d/csr" 2>/dev/null && ls -- *.csr 2>/dev/null | sed 's/\.csr$//'); }
name_of() { echo "app-$(echo "$1" | cut -c5).$INGRESS_DOMAIN"; }

days_left() { # cert file -> whole days left (or -1)
  [ -s "$1" ] || { echo -1; return; }
  e=$(openssl x509 -in "$1" -noout -enddate | cut -d= -f2)
  echo $(( ( $(date -j -f '%b %e %T %Y %Z' "$e" +%s) - $(date +%s) ) / 86400 ))
}

if [ "$mode" = --check ]; then
  rc=0
  for n in $(ids); do l=$(days_left "$d/certs/$n.crt"); echo "$n ($(name_of "$n")): $l days left"; [ "$l" -ge 21 ] || rc=1; done
  exit $rc
fi

echo "==> 1. DNS records at deSEC"
sub=${INGRESS_DOMAIN%."$INGRESS_ZONE"}
[ "$sub" != "$INGRESS_DOMAIN" ] || { echo "INGRESS_DOMAIN must lie under INGRESS_ZONE" >&2; exit 1; }
security find-generic-password -s cloud-ref-desec -a token -w | CR_ZONE="$INGRESS_ZONE" CR_SUB="$sub" CR_IP="$wan" python3 -I -c '
import json, os, sys, urllib.request
t = sys.stdin.read().strip(); z = os.environ["CR_ZONE"]; ip = os.environ["CR_IP"]
want = [{"subname": "%s.%s" % (n, os.environ["CR_SUB"]), "type": "A", "ttl": 3600, "records": [ip]} for n in ("app-a", "app-b")]
h = {"Authorization": "Token " + t, "Content-Type": "application/json"}
def get(sn):
    try:
        return json.load(urllib.request.urlopen(urllib.request.Request("https://desec.io/api/v1/domains/%s/rrsets/%s/A/" % (z, sn), headers=h), timeout=20))["records"]
    except urllib.error.HTTPError as e:
        if e.code == 404: return []
        raise
todo = [w for w in want if not get(w["subname"])]
if todo:
    urllib.request.urlopen(urllib.request.Request("https://desec.io/api/v1/domains/%s/rrsets/" % z, data=json.dumps(todo).encode(), headers=h, method="PATCH"), timeout=20)
for w in want: print("  %s.%s A %s" % (w["subname"], z, ("set to %s (Site A)" % ip) if w in todo else "exists (left to failover.sh)"))'

echo "==> 2. Keys and CSRs on the hosts"
ansible-playbook playbooks/ingress.yml --tags csr >"$d/csr.log" 2>&1 || { tail -20 "$d/csr.log"; exit 1; }
echo "  CSRs: $(cd "$d/csr" && ls | tr "\n" " ")"

echo "==> 3. Issue or renew"
changed=0
for n in $(ids); do
  c="$d/certs/$n.crt"; r="$d/csr/$n.csr"; l=$(days_left "$c"); why=""
  if [ "$mode" = --force ]; then why="forced"
  elif [ "$l" -lt 0 ]; then why="none yet"
  elif [ "$l" -lt 30 ]; then why="$l days left"
  elif [ "$(openssl x509 -in "$c" -noout -pubkey)" != "$(openssl req -in "$r" -noout -pubkey)" ]; then why="key changed"
  fi
  [ -n "$why" ] || { echo "  $n: $l days left, nothing to do"; continue; }
  echo "  $n: issuing ($why)"
  rm -rf "$acme/certificates/$n."*
  if security find-generic-password -s cloud-ref-desec -a token -w | {
       IFS= read -r DESEC_TOKEN; export DESEC_TOKEN
       DESEC_PROPAGATION_TIMEOUT=300 lego run --accept-tos --account-id cloud-ref --path "$acme" \
         --dns desec --dns.resolvers 9.9.9.9:53 --csr "$r" --cert.name "$n" --log.format text >"$d/lego-$n.log" 2>&1; }; then
    f=$(find "$acme" -name "$n.crt" -newer "$r" | head -1)
    [ -n "$f" ] || f=$(find "$acme" -name "$n.crt" | head -1)
    [ -s "$f" ] || { echo "  $n: lego wrote no certificate (log: $d/lego-$n.log)" >&2; exit 1; }
    [ "$(openssl x509 -in "$f" -noout -pubkey)" = "$(openssl req -in "$r" -noout -pubkey)" ] || { echo "  $n: certificate does not match the CSR" >&2; exit 1; }
    cp "$f" "$c.new"; mv -f "$c.new" "$c"; changed=1
    echo "  $n: issued, $(days_left "$c") days, $(openssl x509 -in "$c" -noout -issuer | sed 's/^issuer=//')"
  else
    echo "  $n: lego failed (log: $d/lego-$n.log)" >&2; tail -5 "$d/lego-$n.log" >&2; exit 1
  fi
done

echo "==> 4. Deploy"
ansible-playbook playbooks/ingress.yml >"$d/deploy.log" 2>&1 || { tail -30 "$d/deploy.log"; exit 1; }
grep -E '^(dmz|tenant)' "$d/deploy.log" | sed 's/^/  /'
[ $changed = 1 ] && echo "==> certificates renewed and deployed" || echo "==> deployed (no new certificate)"
