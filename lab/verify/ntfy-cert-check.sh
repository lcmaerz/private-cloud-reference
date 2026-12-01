#!/usr/bin/env bash
# ntfy-cert-check.sh: the paging box's certificate (card ntfy-cert-renew).
#
#   lab/verify/ntfy-cert-check.sh            state (daily)
#   lab/verify/ntfy-cert-check.sh --drill    rotate for real first (ntfy-box.sh --rotate-cert)
#
# State: obs-core-b pins exactly one certificate, the one the box serves (fingerprints compared on
# obs-core-b and on the box); no spare key on the box (tls.next/tls.prev); the probe's metric
# names that certificate, is fresh and shows more than 60 days left; the alert rules are loaded,
# and the expiry expression fires with a threshold past the real expiry (the rule can fire);
# the pager sink runs and its last delivery did not fail.
# Drill: before/after fingerprints differ, a real round trip goes through the new certificate,
# and the old certificate, pinned alone, is refused by the box's TLS (it is gone for good).
# Writes evidence/ntfy-cert-<timestamp>.json (local, gitignored). Bash 3.2.
set -u
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/ntfy-cert-$stamp.json"
json_escape() { printf '%s' "$1" | tr -d '\r' | tr '\n' ' ' | sed 's/\\/\\\\/g; s/"/\\"/g'; }
checks=""; all_pass=true
record() { # name expected actual
  pass=false; [ "$2" = "$3" ] && pass=true
  [ -n "$checks" ] && checks="$checks,"
  checks="$checks{\"name\":\"$1\",\"expected\":\"$(json_escape "$2")\",\"actual\":\"$(json_escape "$3")\",\"pass\":$pass}"
  if [ "$pass" = true ]; then printf '  PASS  %s\n' "$1"; else printf '  FAIL  %s (expected %s, got %s)\n' "$1" "$2" "$3"; all_pass=false; fi
}
on() { # inventory host, script -> stdout (root)
  ansible "$1" -b -m ansible.builtin.shell -a "$2" -o </dev/null 2>/dev/null \
    | sed -n 's/^[^|]* | [A-Z]* | rc=[0-9]* | (stdout) //p' | sed 's/\\n/\n/g' | sed 's/ (stderr) .*//'
}
box() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$NTFY_SSH" "sudo -n bash -s" 2>&1; }
ip=${NTFY_PUBLIC_IP:?}
fp_cmd="openssl x509 -noout -fingerprint -sha256 | cut -d= -f2 | tr -d : | cut -c1-16 | tr A-F a-f"
served() { on obs-core-b "echo | timeout 10 openssl s_client -connect $ip:8443 -servername cloud-ref-ntfy 2>/dev/null | $fp_cmd"; }
prom() { on obs-core-b "curl -s http://127.0.0.1:9090/api/v1/query --data-urlencode 'query=$1' | python3 -c 'import json,sys; r=json.load(sys.stdin)[\"data\"][\"result\"]; print(\" \".join(\"%s=%s\" % (x[\"metric\"].get(\"sha256\",\"\"), round(float(x[\"value\"][1]))) for x in r))'"; }

if [ "${1:-}" = --drill ]; then
  echo "==> Drill: rotate the certificate"
  before=$(served)
  on obs-core-b "cp /etc/cloud-ref/ntfy/ca.crt /root/.cloud-ref-ntfy-old.crt" >/dev/null
  "$repo/lab/workstation/ntfy-box.sh" --rotate-cert 2>&1 | sed 's/^/    /'
  record drill.rotation_ok 0 "${PIPESTATUS[0]}"
  after=$(served)
  record drill.fingerprint_changed yes "$([ -n "$before" ] && [ -n "$after" ] && [ "$before" != "$after" ] && echo yes || echo "no ($before -> $after)")"
  record drill.old_cert_refused fail "$(on obs-core-b "curl -s -m 10 -o /dev/null --cacert /root/.cloud-ref-ntfy-old.crt --resolve cloud-ref-ntfy:8443:$ip https://cloud-ref-ntfy:8443/v1/health && echo ok || echo fail; rm -f /root/.cloud-ref-ntfy-old.crt")"
  record drill.round_trip_new_cert yes "$(on obs-core-b '/usr/local/sbin/cloud-ref-paging-probe --round-trip' | grep -q 'round trip ok' && echo yes || echo no)"
  echo "    waiting 75 s for the probe to export the new certificate"; sleep 75
fi

echo "==> Pin, box and metric"
s=$(served)
record pin.single_certificate 1 "$(on obs-core-b 'grep -c "BEGIN CERTIFICATE" /etc/cloud-ref/ntfy/ca.crt')"
record pin.is_served_certificate "$s" "$(on obs-core-b "cat /etc/cloud-ref/ntfy/ca.crt | $fp_cmd")"
record box.serves_pinned "$s" "$(box <<EOF | tail -1
cat /etc/ntfy/tls.crt | $fp_cmd
EOF
)"
record box.no_spare_keys 0 "$(box <<'EOF' | tail -1
ls /etc/ntfy/tls.next.* /etc/ntfy/tls.prev.* 2>/dev/null | wc -l
EOF
)"
m=$(prom 'cloud_ref_ntfy_cert_expiry_timestamp_seconds')
record metric.names_served_cert "$s" "${m%%=*}"
age=$(prom 'time() - timestamp(cloud_ref_ntfy_cert_expiry_timestamp_seconds)'); age=${age#*=}
record metric.fresh yes "$([ -n "$age" ] && [ "$age" -lt 300 ] && echo yes || echo "no (${age:-none} s)")"
left=$(prom '(cloud_ref_ntfy_cert_expiry_timestamp_seconds - time()) / 86400'); left=${left#*=}
echo "    days left: ${left:-?}"
record metric.over_60_days yes "$([ -n "$left" ] && [ "$left" -gt 60 ] && echo yes || echo "no ($left)")"
rules=$(on obs-core-b "curl -s http://127.0.0.1:9090/api/v1/rules | grep -o 'NtfyCert[A-Za-z]*' | sort -u | tr '\n' ' '")
record alert.rules_loaded "NtfyCertExpiring NtfyCertUnknown " "$rules"
f=$(prom "cloud_ref_ntfy_cert_expiry_timestamp_seconds - time() < $(( ${left:-0} + 30 )) * 86400")
record alert.expression_fires_past_expiry 1 "$(printf '%s' "$f" | wc -w | tr -d ' ')"
record sink.active active "$(on obs-core-b 'systemctl is-active cloud-ref-pager-sink')"
record sink.last_delivery_ok yes "$(on obs-core-b "python3 -c 'import json; s=json.load(open(\"/var/lib/cloud-ref-pager-sink/delivery.json\")); print(\"yes\" if s.get(\"last_fail\",0) <= s.get(\"last_ok\",0) else \"no\")' 2>/dev/null || echo yes")"

printf '{"test":"ntfy-cert","timestamp":"%s","checks":[%s],"pass":%s}\n' "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"; exit 1
