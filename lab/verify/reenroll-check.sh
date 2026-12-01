#!/usr/bin/env bash
# reenroll-check.sh: host certificate expiry, renewal failure and re-enrolment (card reenroll).
#
#   lab/verify/reenroll-check.sh [host]      default edge-gw-a; any edge gateway or CA
#
# Real drill on one platform host (its certificate is briefly replaced; nothing consumes host
# certificates yet):
#   renewal   the renewal unit succeeds; renewal starts with less than 6 days left (a fresh
#             certificate does not need it; the unit's window is 144 h)
#   failure   with the site CA unreachable the unit fails and logs a warning with the hours left
#   expiry    a 5-minute certificate from the site CA is allowed to expire: the unit fails, logs
#             crit with the re-enrolment command, and step-ca refuses to renew it
#   re-enrol  pki.yml (no flags) re-enrols the expired host: new key, 7 days, own site's CA
#   re-key    pki.yml -e reenroll=true on a valid certificate: new key, and the replaced
#             certificate is revoked (renewing it is refused) while the new one renews
# Note: a variable named warn= in an ad-hoc shell command is taken as Ansible's legacy `warn`
# parameter and fails the module; hence warned=.
# Writes evidence/reenroll-<host>-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
h=${1:-edge-gw-a}
case "$h" in
  edge-gw-a|ca-a) s=a; caip=10.90.101.12 ;;
  edge-gw-b|ca-b) s=b; caip=10.90.201.12 ;;
  *) echo "usage: $0 [edge-gw-a|edge-gw-b|ca-a|ca-b]" >&2; exit 2 ;;
esac
ca=ca-$s; S=$(echo $s | tr a-z A-Z)
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/reenroll-$h-$stamp.json"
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
  ansible "$1" -b -m ansible.builtin.shell -a "$2" -o </dev/null 2>/dev/null \
    | sed -n 's/^[^|]* | [A-Z]* | rc=[0-9]* | (stdout) //p' | sed 's/\\n/\n/g'
}
T=/etc/cloud-ref/tls
R=/etc/pki/ca-trust/source/anchors/cloud-ref-root.crt
# Certificate facts on the host: serial, public-key hash, issuer, seconds of validity, unit result.
facts='c='$T'/host.crt
echo serial=$(/usr/bin/step-cli certificate inspect $c --format json | python3 -c "import json,sys; print(json.load(sys.stdin)[\"serial_number\"])")
echo pub=$(/usr/bin/step-cli certificate key $c | sha256sum | cut -c1-16)
echo issuer=$(/usr/bin/step-cli certificate inspect $c --format json | python3 -c "import json,sys; print(json.load(sys.stdin)[\"issuer_dn\"])")
echo secs=$(/usr/bin/step-cli certificate inspect $c --format json | python3 -c "import json,sys; print(json.load(sys.stdin)[\"validity\"][\"length\"])")
echo chain=$(/usr/bin/step-cli certificate verify $c --roots '$R' >/dev/null 2>&1 && echo ok || echo bad)'
unit_run() { # host -> unit result + log lines since the run
  on "$1" "since=\$(date '+%Y-%m-%d %H:%M:%S'); sleep 1
systemctl start cloud-ref-cert-renew.service >/dev/null 2>&1; echo rc=\$?
sleep 1
echo crit=\$(journalctl -q -t cloud-ref-cert -p crit --since \"\$since\" | grep -c 're-enrol from the workstation')
echo renewed=\$(journalctl -q -t cloud-ref-cert --since \"\$since\" | grep -c 'certificate host renewed')"
}

echo "==> re-enrolment drill on $h (site CA $ca)"

# --- renewal threshold and normal run --------------------------------------------------------
b=$(on "$h" "$facts
echo fresh_needs=\$(/usr/bin/step-cli certificate needs-renewal $T/host.crt --expires-in 144h >/dev/null 2>&1 && echo yes || echo no)
echo timer=\$(systemctl is-active cloud-ref-cert-renew.timer)")
record renew.timer_active active "$(val "$b" timer)"
r=$(unit_run "$h")
record renew.unit_succeeds 0 "$(val "$r" rc)"
a=$(on "$h" "echo fresh_needs=\$(/usr/bin/step-cli certificate needs-renewal $T/host.crt --expires-in 144h >/dev/null 2>&1 && echo yes || echo no)
echo week_needs=\$(/usr/bin/step-cli certificate needs-renewal $T/host.crt --expires-in 169h >/dev/null 2>&1 && echo yes || echo no)")
record renew.fresh_cert_not_due no "$(val "$a" fresh_needs)"
record renew.due_within_a_week yes "$(val "$a" week_needs)"
record renew.threshold_6d 1 "$(on "$h" "grep -c 'CLOUD_REF_RENEW_WITHIN:-144h' /usr/local/sbin/cloud-ref-cert-renew")"

# --- renewal failure (site CA unreachable) -----------------------------------------------------
# A CA URL that refuses at once (loopback, closed port); the threshold is raised so the fresh
# certificate is due.
r=$(on "$h" "since=\$(date '+%Y-%m-%d %H:%M:%S'); sleep 1
systemctl set-environment CLOUD_REF_CA_URL=https://127.0.0.1:1 CLOUD_REF_RENEW_WITHIN=168h
timeout 120 systemctl start cloud-ref-cert-renew.service >/dev/null 2>&1; echo rc=\$?
systemctl unset-environment CLOUD_REF_CA_URL CLOUD_REF_RENEW_WITHIN
sleep 1
echo warned=\$(journalctl -q -t cloud-ref-cert -p warning --since \"\$since\" | grep -c 'renewal failed against https://127.0.0.1:1, [0-9]* h left')
echo state=\$(systemctl is-failed cloud-ref-cert-renew.service)
systemctl reset-failed cloud-ref-cert-renew.service")
record failure.unit_fails 1 "$(val "$r" rc)"
record failure.warning_with_hours_left 1 "$(val "$r" warned)"
record failure.unit_state_failed failed "$(val "$r" state)"

# --- expiry ----------------------------------------------------------------------------------
# A 5-minute certificate (the CA's minimum) for the host's name, key generated on the host. The
# one-time token (single use, 5 minutes, this name only) passes through the local ansible argv.
fqdn=$h.msp.internal
tok=$(on "$ca" "/usr/bin/step-cli ca token $fqdn --provisioner cloud-ref-ansible --provisioner-password-file /etc/step-ca/secrets/provisioner-password --ca-url https://$caip --root /etc/step-ca/certs/root_ca.crt --not-after 5m 2>/dev/null")
e=$(on "$h" "umask 077; /usr/bin/step-cli ca certificate $fqdn $T/host.crt $T/host.key --token '$tok' --not-after 5m --ca-url https://$caip --root $R --force >/dev/null 2>&1 && echo issued=yes || echo issued=no
$facts")
tok=
record expiry.short_cert_issued yes "$(val "$e" issued)"
record expiry.short_cert_5min yes "$([ "$(val "$e" secs)" -le 420 ] 2>/dev/null && echo yes || echo "no ($(val "$e" secs) s)")"
short_pub=$(val "$e" pub)
echo "    waiting for the 5-minute certificate to expire"
i=0; x=no
while [ $i -lt 50 ]; do
  x=$(on "$h" "openssl x509 -in $T/host.crt -noout -checkend 0 >/dev/null && echo no || echo yes")
  [ "$x" = yes ] && break
  sleep 10; i=$((i + 1))
done
record expiry.cert_expired yes "$x"
r=$(unit_run "$h")
record expiry.unit_fails 1 "$(val "$r" rc)"
record expiry.crit_with_reenrol_command 1 "$(val "$r" crit)"
d=$(on "$h" "/usr/bin/step-cli ca renew --force --ca-url https://$caip --root $R $T/host.crt $T/host.key >/dev/null 2>&1 && echo renew=accepted || echo renew=refused
systemctl reset-failed cloud-ref-cert-renew.service")
record expiry.ca_refuses_renewal refused "$(val "$d" renew)"

# --- re-enrolment (playbook, no flags) -----------------------------------------------------------
ansible-playbook playbooks/pki.yml --limit "$h" >/dev/null 2>&1; rc=$?
n=$(on "$h" "$facts")
record reenrol.playbook_ok 0 "$rc"
record reenrol.cert_valid ok "$(val "$n" chain)"
record reenrol.own_site_ca "CN=cloud-ref Intermediate CA $S" "$(val "$n" issuer)"
record reenrol.full_7d yes "$([ "$(val "$n" secs)" -gt 600000 ] && [ "$(val "$n" secs)" -le 604920 ] 2>/dev/null && echo yes || echo "no ($(val "$n" secs) s)")"
record reenrol.new_key yes "$([ -n "$(val "$n" pub)" ] && [ "$(val "$n" pub)" != "$short_pub" ] && echo yes || echo no)"
r=$(unit_run "$h")
record reenrol.unit_succeeds 0 "$(val "$r" rc)"

# --- re-key of a valid certificate (reenroll=true) -----------------------------------------------
on "$h" "umask 077; mkdir -p /root/cloud-ref/reenroll-drill; cp $T/host.crt $T/host.key /root/cloud-ref/reenroll-drill/" >/dev/null
k0=$(on "$h" "$facts")
ansible-playbook playbooks/pki.yml --limit "$h" -e reenroll=true >/dev/null 2>&1; rc=$?
k1=$(on "$h" "$facts
d=/root/cloud-ref/reenroll-drill
echo old_renew=\$(/usr/bin/step-cli ca renew --force --ca-url https://$caip --root $R \$d/host.crt \$d/host.key >/dev/null 2>&1 && echo accepted || echo refused)
rm -rf \$d
echo new_renew=\$(/usr/bin/step-cli ca renew --force --ca-url https://$caip --root $R $T/host.crt $T/host.key >/dev/null 2>&1 && echo ok || echo failed)
echo logged=\$(journalctl -q -t cloud-ref-cert -p notice --since '-10min' | grep -c 'previous serial $(val "$k0" serial) to be revoked')")
record rekey.playbook_ok 0 "$rc"
record rekey.new_serial yes "$([ "$(val "$k1" serial)" != "$(val "$k0" serial)" ] && echo yes || echo no)"
record rekey.new_key yes "$([ -n "$(val "$k1" pub)" ] && [ "$(val "$k1" pub)" != "$(val "$k0" pub)" ] && echo yes || echo no)"
record rekey.old_cert_renewal_refused refused "$(val "$k1" old_renew)"
# The client only says "unauthorized"; the CA's log names the reason.
record rekey.ca_says_revoked yes "$([ "$(on "$ca" "journalctl -u step-ca --since '-5min' --no-pager | grep -c 'authorizeRenew: certificate has been revoked'")" -ge 1 ] 2>/dev/null && echo yes || echo no)"
record rekey.new_cert_renews ok "$(val "$k1" new_renew)"
record rekey.logged 1 "$(val "$k1" logged)"
f=$(on "$h" "$facts
echo timer=\$(systemctl is-active cloud-ref-cert-renew.timer)
echo leftovers=\$(ls $T | grep -c '\\.new\$'; ls -d /root/cloud-ref/reenroll-drill 2>/dev/null | wc -l)")
record final.cert_valid ok "$(val "$f" chain)"
record final.timer_active active "$(val "$f" timer)"
record final.no_leftovers "0 0" "$(val "$f" leftovers)"

printf '{"test":"reenroll","host":"%s","timestamp":"%s","checks":[%s],"pass":%s}\n' "$h" "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
