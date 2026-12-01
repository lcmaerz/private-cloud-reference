#!/usr/bin/env bash
# sec-receivers-check.sh: per-tenant security pipelines end to end (card sec-receivers).
#
#   lab/verify/sec-receivers-check.sh
#
# Plants marked events on both tenant VMs (execve with an IBAN, a card number, an undotted AHV
# after --ahv, a hex-encoded argument; a yara canary file; a write to the audited /tmp/canary)
# and checks on obs-core-b's Loki (loopback, per OrgID):
#   isolation   each tenant's events only under its own OrgID; labels exactly the gateway's
#               (tenant_id, data_class from the receiver port, stream=security)
#   redaction   IBAN, PAN, AHV replaced, hex-encoded arguments dropped whole; none of the raw
#               values anywhere in either OrgID
#   detection   the yara finding and the audit canary record arrive
# obs-core-b's proxy (from alloy-gw-a, with the real pipeline certificates):
#   a push carrying a forged X-Scope-OrgID lands under the certificate's OrgID; reads, labels,
#   readiness and GET on push are 403; no client certificate 400; a ca-a certificate that is
#   not a pipeline certificate 403; obs-core-b's own ca-b certificate 403; Loki's port is
#   unreachable; ca-b refuses to issue a pipeline name (Site A name)
# receivers (from the tenant VMs): only the own port is reachable; TLS without a client
#   certificate fails, with the agent certificate succeeds; agent limits in force
# Writes evidence/sec-receivers-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/sec-receivers-$stamp.json"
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
    | sed -n 's/^[^|]* | [A-Z]* | rc=[0-9]* | (stdout) //p' | sed 's/\\n/\n/g' | sed 's/ (stderr) .*//'
}
R=$(date +%s); start=$((R - 5))
ROOT=/etc/pki/ca-trust/source/anchors/cloud-ref-root.crt
T=/etc/cloud-ref/tls
echo "==> security pipelines (run $R)"

# --- plant events on both tenants ---------------------------------------------------------
for t in a b; do
  on "tenant-$t-app-01" "/usr/bin/true cr-$R-$t-iban CH9300762011623852957
/usr/bin/true cr-$R-$t-pan 4111111111111111
/usr/bin/true cr-$R-$t-ahv --ahv 7569217076985
/usr/bin/true cr-$R-$t-hex 'spaced DE89 3704 0044 0532 0130 00'
printf 'CLOUD-REF-CANARY-7f3a91\n' > /tmp/cr-$R-$t.canary
date > /tmp/canary
echo planted=1" >/dev/null
done

# --- proxy checks from alloy-gw-a --------------------------------------------------------------
P=$(on alloy-gw-a "u=https://obs-core-b.msp.internal; r='--resolve obs-core-b.msp.internal:443:10.90.201.10 --cacert $ROOT -s -o /dev/null -m 10 -w %{http_code}'
a='--cert $T/sec-tenant-a.crt --key $T/sec-tenant-a.key'
body='{\"streams\":[{\"stream\":{\"stream\":\"security\"},\"values\":[[\"'\$(date +%s%N)'\",\"cr-$R-forged\"]]}]}'
echo forged_push=\$(curl \$r \$a -H 'X-Scope-OrgID: security-tenant-b' -H 'Content-Type: application/json' -X POST --data \"\$body\" \$u/loki/api/v1/push)
echo read_query=\$(curl \$r \$a \"\$u/loki/api/v1/query_range?query=%7Bstream%3D%22security%22%7D\")
echo read_labels=\$(curl \$r \$a \$u/loki/api/v1/labels)
echo read_ready=\$(curl \$r \$a \$u/ready)
echo push_get=\$(curl \$r \$a \$u/loki/api/v1/push)
echo no_cert=\$(curl \$r -X POST \$u/loki/api/v1/push)
echo non_pipeline_cert=\$(curl \$r --cert $T/host.crt --key $T/host.key -X POST --data \"\$body\" -H 'Content-Type: application/json' \$u/loki/api/v1/push)
echo loki_port=\$(timeout 5 bash -c '</dev/tcp/10.90.201.10/3100' 2>/dev/null && echo open || echo blocked)")
record proxy.push_with_forged_orgid_accepted 204 "$(val "$P" forged_push)"
record proxy.query_refused 403 "$(val "$P" read_query)"
record proxy.labels_refused 403 "$(val "$P" read_labels)"
record proxy.ready_refused 403 "$(val "$P" read_ready)"
record proxy.get_on_push_refused 403 "$(val "$P" push_get)"
record proxy.no_client_cert_refused 400 "$(val "$P" no_cert)"
record proxy.non_pipeline_ca_a_cert_refused 403 "$(val "$P" non_pipeline_cert)"
record proxy.loki_port_unreachable blocked "$(val "$P" loki_port)"
B=$(on obs-core-b "echo own_cert=\$(curl -s -o /dev/null -m 10 -w %{http_code} --resolve obs-core-b.msp.internal:443:10.90.201.10 --cacert $ROOT --cert $T/host.crt --key $T/host.key -X POST https://obs-core-b.msp.internal/loki/api/v1/push)
echo loki_listen=\$(ss -Hltn | awk '{print \$4}' | grep -E ':(3100|9095)\$' | sort | xargs)")
record proxy.ca_b_cert_refused 403 "$(val "$B" own_cert)"
record obs.loki_on_loopback_only "127.0.0.1:3100 127.0.0.1:9095" "$(val "$B" loki_listen)"
C=$(on ca-b "t=\$(/usr/bin/step-cli ca token sec-tenant-a.alloy-gw-a.msp.internal --provisioner cloud-ref-ansible --provisioner-password-file /etc/step-ca/secrets/provisioner-password --ca-url https://10.90.201.12 --root /etc/step-ca/certs/root_ca.crt --not-after 5m 2>/dev/null)
/usr/bin/step-cli ca certificate sec-tenant-a.alloy-gw-a.msp.internal /tmp/cr-sec.crt /tmp/cr-sec.key --token \"\$t\" --ca-url https://10.90.201.12 --root /etc/step-ca/certs/root_ca.crt --force >/dev/null 2>&1 && echo issue=issued || echo issue=refused; rm -f /tmp/cr-sec.crt /tmp/cr-sec.key")
record pki.ca_b_refuses_pipeline_name refused "$(val "$C" issue)"

# --- receivers from the tenants --------------------------------------------------------------
for t in a b; do
  case $t in a) own=43181; other=43182 ;; *) own=43182; other=43181 ;; esac
  r=$(on "tenant-$t-app-01" "echo own_port=\$(timeout 4 bash -c '</dev/tcp/10.90.101.10/$own' 2>/dev/null && echo open || echo blocked)
echo other_port=\$(timeout 4 bash -c '</dev/tcp/10.90.101.10/$other' 2>/dev/null && echo open || echo blocked)
curl -s -o /dev/null -m 6 --http2-prior-knowledge --cacert $ROOT --resolve alloy-gw-a.msp.internal:$own:10.90.101.10 https://alloy-gw-a.msp.internal:$own/ ; echo no_cert_rc=\$?
curl -s -o /dev/null -m 6 --http2 --cacert $ROOT --cert $T/alloy.crt --key $T/alloy.key --resolve alloy-gw-a.msp.internal:$own:10.90.101.10 https://alloy-gw-a.msp.internal:$own/ ; echo with_cert_rc=\$?
echo mem=\$(systemctl show alloy -p MemoryMax --value) cpu=\$(systemctl show alloy -p CPUQuotaPerSecUSec --value) active=\$(systemctl is-active alloy)")
  record "tenant_$t.own_receiver_reachable" open "$(val "$r" own_port)"
  record "tenant_$t.other_receiver_blocked" blocked "$(val "$r" other_port)"
  record "tenant_$t.receiver_refuses_without_client_cert" yes "$([ "$(val "$r" no_cert_rc)" != 0 ] && echo yes || echo "no (rc $(val "$r" no_cert_rc))")"
  record "tenant_$t.receiver_accepts_agent_cert" 0 "$(val "$r" with_cert_rc)"
  record "tenant_$t.agent_limits" "201326592 150ms active" "$(printf '%s' "$r" | sed -n 's/^mem=\([0-9]*\) cpu=\([0-9a-z]*\) active=\([a-z]*\)$/\1 \2 \3/p')"
done

# --- Loki contents ---------------------------------------------------------------------------
echo "    waiting for the events to reach Loki"
ansible obs-core-b -b -m ansible.builtin.copy -a "src=$here/sec-query.py dest=/root/cr-sec-query.py mode=0700" >/dev/null 2>&1
q=""; i=0
while [ $i -lt 18 ]; do
  q=$(on obs-core-b "python3 /root/cr-sec-query.py $R $start")
  [ "$(val "$q" a_has_a)" -ge 4 ] 2>/dev/null && [ "$(val "$q" b_has_b)" -ge 4 ] 2>/dev/null \
    && [ "$(val "$q" a_yara_a)" -ge 1 ] 2>/dev/null && [ "$(val "$q" b_yara_b)" -ge 1 ] 2>/dev/null && break
  sleep 10; i=$((i + 1))
done
on obs-core-b "rm -f /root/cr-sec-query.py" >/dev/null
for t in a b; do
  o=$([ $t = a ] && echo b || echo a); c=$([ $t = a ] && echo c3 || echo c2)
  record "loki.$t.own_events_arrive" yes "$([ "$(val "$q" ${t}_has_${t})" -ge 4 ] 2>/dev/null && echo yes || echo "no ($(val "$q" ${t}_has_${t}))")"
  record "loki.$t.other_tenant_events_absent" 0 "$(val "$q" ${t}_has_${o})"
  record "loki.$t.labels_from_gateway" "{\"data_class\": \"$c\", \"stream\": \"security\", \"tenant_id\": \"$t\"}" "$(val "$q" ${t}_labels)"
  record "loki.$t.iban_redacted" yes "$(val "$q" ${t}_iban_redacted)"
  record "loki.$t.pan_redacted" yes "$(val "$q" ${t}_pan_redacted)"
  record "loki.$t.ahv_after_keyword_arg_redacted" yes "$(val "$q" ${t}_ahv_redacted)"
  record "loki.$t.hex_argument_dropped" yes "$(val "$q" ${t}_hex_redacted)"
  record "loki.$t.no_raw_values" "0 0 0 0" "$(val "$q" ${t}_raw_iban) $(val "$q" ${t}_raw_pan) $(val "$q" ${t}_raw_ahv) $(val "$q" ${t}_raw_hex)"
  record "loki.$t.yara_finding_arrives" yes "$([ "$(val "$q" ${t}_yara_${t})" -ge 1 ] 2>/dev/null && echo yes || echo no)"
  record "loki.$t.no_yara_finding_of_other_tenant" 0 "$(val "$q" ${t}_yara_${o})"
  record "loki.$t.audit_canary_arrives" yes "$([ "$(val "$q" ${t}_audit_canary)" -ge 1 ] 2>/dev/null && echo yes || echo no)"
done
record loki.forged_header_lands_under_cert_orgid "1 0" "$(val "$q" a_forged) $(val "$q" b_forged)"

for t in a b; do on "tenant-$t-app-01" "rm -f /tmp/cr-$R-$t.canary" >/dev/null; done

printf '{"test":"sec-receivers","run":"%s","timestamp":"%s","checks":[%s],"pass":%s}\n' "$R" "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
