#!/usr/bin/env bash
# pki-check.sh: offline root, per-site intermediates, platform host certificates (card
# pki-split, S-02).
#
#   lab/verify/pki-check.sh            checks
#   lab/verify/pki-check.sh --drill    + S-02 drill: ca-a shut down, Site B still renews,
#                                        Site A cannot until ca-a is back (ca-a restarted)
#
# root:      encrypted on the workstation; no CA VM holds a private key matching the root
# CAs:       step-ca healthy over TLS; intermediate chains to the root, pathlen 0, at most 1 year,
#            critical name constraints: DNS msp.internal, IPs of its own site only
# policy:    ca-a refuses a Site B name, a Site B address and a lifetime over 7 days; ca-b
#            refuses a Site A name (requests made on the CA with its own provisioner)
# hosts:     edge gateways and CAs: certificate chains to the root, issued by their own site's
#            intermediate, at most 7 days, renewal timer active, a forced renewal works
# Writes evidence/pki-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
drill=0; [ "${1:-}" = --drill ] && drill=1
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
cd "$repo" || exit 1
ROOT_CRT=$(lab/workstation/pki-root.sh cert)
ROOT_KEY="${ROOT_CRT%.crt}.key"

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/pki-$stamp.json"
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
val() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1; }
on() { # inventory host, script -> stdout (root)
  ansible "$1" -b -m ansible.builtin.shell -a "$2" -o 2>/dev/null \
    | sed -n 's/^[^|]* | [A-Z]* | rc=[0-9]* | (stdout) //p' | sed 's/\\n/\n/g'
}

echo "==> PKI check"

# --- root ------------------------------------------------------------------------------
record root.key_encrypted yes "$(sed -n 2p "$ROOT_KEY" | grep -q 'Proc-Type: 4,ENCRYPTED' && echo yes || echo no)"
record root.self_signed_ca yes "$(step certificate inspect "$ROOT_CRT" --format json | python3 -I -c 'import json,sys; c=json.load(sys.stdin); print("yes" if c["issuer_dn"]==c["subject_dn"]=="CN=cloud-ref Root CA" and c["extensions"]["basic_constraints"]["is_ca"] else "no")')"
root_pub=$(step certificate key "$ROOT_CRT" | shasum -a 256 | cut -c1-16)

# --- CAs -------------------------------------------------------------------------------
for s in a b; do
  ca=ca-$s
  case $s in a) ips="10.90.254.1/32 10.90.96.0/19"; other=b ;; *) ips="10.90.192.0/19 10.90.252.0/24 10.90.254.2/32"; other=a ;; esac
  r=$(on $ca "echo health=\$(curl -s --cacert /etc/step-ca/certs/root_ca.crt https://\$(hostname -I | awk '{print \$1}')/health | grep -c '\"status\":\"ok\"');
echo chain=\$(/usr/bin/step-cli certificate verify /etc/step-ca/certs/intermediate_ca.crt --roots /etc/step-ca/certs/root_ca.crt >/dev/null 2>&1 && echo ok || echo bad);
# Text form: the JSON view reports name constraints as non-critical even when they are.
/usr/bin/step-cli certificate inspect /etc/step-ca/certs/intermediate_ca.crt > /tmp/cr-inter.txt;
echo pathlen=\$(grep -o 'pathlen:[0-9]*' /tmp/cr-inter.txt | cut -d: -f2);
echo days=\$(( ( \$(date -d \"\$(sed -n 's/^ *Not After *: //p' /tmp/cr-inter.txt)\" +%s) - \$(date -d \"\$(sed -n 's/^ *Not Before *: //p' /tmp/cr-inter.txt)\" +%s) ) / 86400 ));
echo nc_critical=\$(grep -c 'Name Constraints: critical' /tmp/cr-inter.txt);
echo nc_dns=\$(sed -n '/Name Constraints/,/Signature Algorithm/p' /tmp/cr-inter.txt | sed -n 's/^ *DNS: //p' | tr ',' ' ' | xargs -n1 | sort | xargs);
echo nc_ip=\$(sed -n '/Name Constraints/,/Signature Algorithm/p' /tmp/cr-inter.txt | sed -n 's/^ *IP Range: //p' | tr ',' ' ' | xargs -n1 | sort | xargs);
rm -f /tmp/cr-inter.txt;
echo root_pub_match=\$(for f in /etc/step-ca/secrets/intermediate_ca_key; do /usr/bin/step-cli crypto key public \"\$f\" --password-file /etc/step-ca/secrets/password 2>/dev/null | sha256sum | cut -c1-16; done | grep -c \"^$root_pub\$\");
echo done=1")
  rk=$(on $ca "find / -xdev \\( -name '*root*key*' -o -name 'root_ca.key' \\) 2>/dev/null | wc -l")
  record "$ca.health" 1 "$(val "$r" health)"
  record "$ca.intermediate_chains_to_root" ok "$(val "$r" chain)"
  record "$ca.intermediate_pathlen_0" 0 "$(val "$r" pathlen)"
  record "$ca.intermediate_at_most_1y" yes "$([ "$(val "$r" days)" -le 366 ] 2>/dev/null && echo yes || echo "no ($(val "$r" days) d)")"
  record "$ca.name_constraints_critical" 1 "$(val "$r" nc_critical)"
  record "$ca.name_constraints_dns" msp.internal "$(val "$r" nc_dns)"
  record "$ca.name_constraints_own_site_ips" "$ips" "$(val "$r" nc_ip)"
  record "$ca.no_root_key_file" 0 "$(printf '%s' "$rk" | tr -d '[:space:]')"
  record "$ca.intermediate_key_is_not_root" 0 "$(val "$r" root_pub_match)"
  # Policy: requests on the CA itself with its own provisioner.
  p=$(on $ca "ca=https://\$(hostname -I | awk '{print \$1}'); r=/etc/step-ca/certs/root_ca.crt; pw=/etc/step-ca/secrets/provisioner-password
try() { t=\$(/usr/bin/step-cli ca token \"\$1\" \$2 --provisioner cloud-ref-ansible --provisioner-password-file \$pw --ca-url \$ca --root \$r --not-after 5m 2>/dev/null) || { echo token_refused; return; }
  /usr/bin/step-cli ca certificate \"\$1\" /tmp/cr-pki-test.crt /tmp/cr-pki-test.key --token \"\$t\" --ca-url \$ca --root \$r \$3 --force >/dev/null 2>&1 && echo issued || echo refused; rm -f /tmp/cr-pki-test.crt /tmp/cr-pki-test.key; }
echo other_site_name=\$(try edge-gw-$other.msp.internal '')
echo other_site_ip=\$(try edge-gw-$s.msp.internal '--san edge-gw-$s.msp.internal --san 10.90.$([ $s = a ] && echo 201 || echo 101).12')
echo too_long=\$(try edge-gw-$s.msp.internal '' '--not-after 200h')
echo own_ok=\$(try edge-gw-$s.msp.internal '')")
  record "$ca.policy_refuses_other_site_name" refused "$(val "$p" other_site_name)"
  record "$ca.policy_refuses_other_site_ip" refused "$(val "$p" other_site_ip)"
  record "$ca.refuses_over_7_days" refused "$(val "$p" too_long)"
  record "$ca.control_issues_own_site_name" issued "$(val "$p" own_ok)"
done

# --- host certificates ---------------------------------------------------------------------
hostcert() { # inventory host, site letter
  on "$1" "c=/etc/cloud-ref/tls/host.crt; r=/etc/pki/ca-trust/source/anchors/cloud-ref-root.crt
echo chain=\$(/usr/bin/step-cli certificate verify \$c --roots \$r >/dev/null 2>&1 && echo ok || echo bad)
echo issuer=\$(/usr/bin/step-cli certificate inspect \$c --format json | python3 -c 'import json,sys; print(json.load(sys.stdin)[\"issuer_dn\"])')
echo secs=\$(/usr/bin/step-cli certificate inspect \$c --format json | python3 -c 'import json,sys; print(json.load(sys.stdin)[\"validity\"][\"length\"])')
echo key_perm=\$(stat -c %a /etc/cloud-ref/tls/host.key)
echo timer=\$(systemctl is-active cloud-ref-cert-renew.timer)
s0=\$(/usr/bin/step-cli certificate inspect \$c --format json | python3 -c 'import json,sys; print(json.load(sys.stdin)[\"serial_number\"])')
/usr/bin/step-cli ca renew --force --ca-url https://\$(grep -o 'https://[0-9.]*' /etc/systemd/system/cloud-ref-cert-renew.service | head -1 | cut -d/ -f3) --root \$r \$c /etc/cloud-ref/tls/host.key >/dev/null 2>&1
s1=\$(/usr/bin/step-cli certificate inspect \$c --format json | python3 -c 'import json,sys; print(json.load(sys.stdin)[\"serial_number\"])')
echo renewed=\$([ \"\$s0\" != \"\$s1\" ] && echo yes || echo no)"
}
for h in edge-gw-a ca-a edge-gw-b ca-b; do
  s=${h##*-}; S=$(echo "$s" | tr a-z A-Z)
  r=$(hostcert "$h" "$s")
  record "$h.cert_chains_to_root" ok "$(val "$r" chain)"
  record "$h.cert_from_own_site_ca" "CN=cloud-ref Intermediate CA $S" "$(val "$r" issuer)"
  record "$h.cert_at_most_7d" yes "$([ "$(val "$r" secs)" -le 604920 ] 2>/dev/null && echo yes || echo "no ($(val "$r" secs) s)")"
  record "$h.key_mode_600" 600 "$(val "$r" key_perm)"
  record "$h.renew_timer" active "$(val "$r" timer)"
  record "$h.forced_renewal_works" yes "$(val "$r" renewed)"
done

# --- S-02 drill ------------------------------------------------------------------------------
if [ $drill = 1 ]; then
  echo "    drill: ca-a shut down; Site B must still renew, Site A must not until ca-a is back"
  asudo="sudo -n "; [ "${SITE_A_SSH%@*}" = root ] && asudo=""
  ssh -o BatchMode=yes "$SITE_A_SSH" "${asudo}qm shutdown 8112 --timeout 90" </dev/null >/dev/null 2>&1
  renew() { on "$1" "/usr/bin/step-cli ca renew --force --ca-url https://$2 --root /etc/pki/ca-trust/source/anchors/cloud-ref-root.crt /etc/cloud-ref/tls/host.crt /etc/cloud-ref/tls/host.key >/dev/null 2>&1 && echo ok || echo failed"; }
  record drill.ca_a_down stopped "$(ssh -o BatchMode=yes "$SITE_A_SSH" "${asudo}qm status 8112" </dev/null 2>/dev/null | awk '{print $2}')"
  record drill.site_b_renews_with_ca_a_down ok "$(renew edge-gw-b 10.90.201.12)"
  record drill.site_a_cannot_renew_with_ca_a_down failed "$(renew edge-gw-a 10.90.101.12)"
  ssh -o BatchMode=yes "$SITE_A_SSH" "${asudo}qm start 8112" </dev/null >/dev/null 2>&1
  i=0; h=0
  while [ $i -lt 30 ]; do h=$(on edge-gw-a "curl -s --cacert /etc/pki/ca-trust/source/anchors/cloud-ref-root.crt https://10.90.101.12/health | grep -c ok"); [ "${h:-0}" = 1 ] && break; sleep 5; i=$((i + 1)); done
  record drill.ca_a_back yes "$([ "${h:-0}" = 1 ] && echo yes || echo no)"
  record drill.site_a_renews_again ok "$(renew edge-gw-a 10.90.101.12)"
fi

printf '{"test":"pki","drill":%s,"timestamp":"%s","root_pub":"%s","checks":[%s],"pass":%s}\n' "$([ $drill = 1 ] && echo true || echo false)" "$ts" "$root_pub" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
