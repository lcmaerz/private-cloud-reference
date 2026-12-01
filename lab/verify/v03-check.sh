#!/usr/bin/env bash
# v03-check.sh: V-03, scrubbing and access control on the application log path (card v03-v05).
#
#   lab/verify/v03-check.sh
#
# Writes marked JSON lines through each tenant's app (journal, SYSLOG_IDENTIFIER=cloud-ref-app)
# and checks on obs-core-b's Loki (loopback):
#   allowlist (tenant A, C3)  only timestamp/level/service/event_code/request_id stored; free
#                             text (an IBAN in "message", an e-mail field) gone; a non-JSON line
#                             dropped; PII inside an allowed field redacted by the corpus;
#                             corpus negatives inside allowed fields unchanged
#   regex (tenant B, C2)      free text kept, IBAN/PAN/AHV in it redacted; every corpus negative
#                             line comes back unchanged
#   isolation                 each tenant's lines under its own app OrgID only; no raw value
#   access control            alloy-gw-a's app write certificate cannot read (query, labels: 403)
#                             or delete through Nginx (403)
#   ruler                     a push past the gateway (pipeline certificate straight to
#                             obs-core-b) with a raw IBAN fires PIIScrubbingBypassDetected for
#                             tenant A only; the page carries only alert name, severity, site,
#                             tenant, runbook URL
#   deletion                  the bypass line is deleted through the API (loopback); a retry loop
#                             asserts it is gone while the tenant's other lines stay; the alert
#                             resolves
# Writes evidence/v03-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/v03-$stamp.json"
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
put() { # host, local file, remote path
  ansible "$1" -b -m ansible.builtin.copy -a "src=$2 dest=$3 mode=0600" </dev/null >/dev/null 2>&1
}
R=$(date +%s); start=$((R - 5))
ROOT=/etc/pki/ca-trust/source/anchors/cloud-ref-root.crt
T=/etc/cloud-ref/tls
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
echo "==> V-03 scrubbing and access control (run $R)"

# --- plant lines through each tenant's app -----------------------------------------------------
python3 -I - "$R" "$tmp" "$repo/config/scrub/corpus.json" <<'PY'
import json, sys, time
R, tmp, corpus = sys.argv[1], sys.argv[2], sys.argv[3]
now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
neg = json.load(open(corpus))["negative"]
a = [
    {"timestamp": now, "level": "info", "service": "pay", "event_code": "PAY_OK", "request_id": "cr-%s-a-allow" % R,
     "message": "customer CH9300762011623852957 paid", "email": "jane@example.ch"},
    {"timestamp": now, "level": "info", "service": "cr-%s-a-field" % R, "event_code": "PAY", "request_id": "CH9300762011623852957"},
    {"timestamp": now, "level": "info", "service": "cr-%s-a-neg" % R, "event_code": "TLS13 HANDSHAKE COMPLETE",
     "request_id": "41111111-1111-4111-8111-111111111111"},
]
with open(tmp + "/a.jsonl", "w") as f:
    for x in a: f.write(json.dumps(x) + "\n")
    f.write("cr-%s-a-plain not json: IBAN CH9300762011623852957\n" % R)
b = [{"timestamp": now, "level": "warn", "service": "refunds", "event_code": "REFUND", "request_id": "cr-%s-b-pii" % R,
      "message": "refund 4111111111111111 to CH9300762011623852957 for AHV 7569217076985"}]
b += [{"timestamp": now, "level": "info", "service": "noise", "event_code": "NEG", "request_id": "cr-%s-b-neg-%02d" % (R, i), "message": n}
      for i, n in enumerate(neg)]
with open(tmp + "/b.jsonl", "w") as f:
    for x in b: f.write(json.dumps(x) + "\n")
json.dump(neg, open(tmp + "/neg.json", "w"))
PY
for t in a b; do
  put "tenant-$t-app-01" "$tmp/$t.jsonl" /root/cr-v03.jsonl
  on "tenant-$t-app-01" "systemd-cat -t cloud-ref-app < /root/cr-v03.jsonl; rm -f /root/cr-v03.jsonl; echo ok=1" >/dev/null
done
put obs-core-b "$here/v03-query.py" /root/cr-v03-query.py
put obs-core-b "$tmp/neg.json" /root/cr-v03-neg.json

echo "    waiting for the lines to reach Loki"
q=""; i=0
while [ $i -lt 18 ]; do
  q=$(on obs-core-b "python3 /root/cr-v03-query.py $R $start /root/cr-v03-neg.json")
  [ "$(val "$q" a_count)" -ge 3 ] 2>/dev/null && [ "$(val "$q" b_negatives_received)" -ge 29 ] 2>/dev/null && break
  sleep 10; i=$((i + 1))
done
nneg=$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["negative"]))' "$repo/config/scrub/corpus.json")
record allowlist.a.line_present 1 "$(val "$q" a_allow_present)"
record allowlist.a.only_allowed_fields "event_code,level,request_id,service,timestamp" "$(val "$q" a_allow_keys)"
record allowlist.a.non_json_line_dropped yes "$(val "$q" a_plain_line_dropped)"
record allowlist.a.pii_in_allowed_field_redacted "[REDACTED:iban]" "$(val "$q" a_field_pii_redacted)"
record allowlist.a.negatives_in_allowed_fields_unchanged "TLS13 HANDSHAKE COMPLETE|41111111-1111-4111-8111-111111111111" "$(val "$q" a_negative_fields)"
record regex.b.free_text_kept_and_redacted "refund [REDACTED:pan] to [REDACTED:iban] for AHV [REDACTED:ahv]" "$(val "$q" b_pii_message)"
record regex.b.all_corpus_negatives_received "$nneg" "$(val "$q" b_negatives_received)"
record regex.b.corpus_negatives_unchanged 0 "$(val "$q" b_negatives_changed)"
record isolation.a_has_no_b_lines 0 "$(val "$q" a_has_b_marker)"
record isolation.b_has_no_a_lines 0 "$(val "$q" b_has_a_marker)"
record isolation.no_raw_value_stored 0 "$(val "$q" raw_values_anywhere)"

# --- access control at obs-core-b's Nginx (alloy-gw-a, app write certificate) -------------------
P=$(on alloy-gw-a "r='--resolve obs-core-b.msp.internal:443:10.90.201.10 --cacert $ROOT -s -o /dev/null -m 10 -w %{http_code}'
a='--cert $T/app-tenant-a.crt --key $T/app-tenant-a.key'; u=https://obs-core-b.msp.internal
echo query=\$(curl \$r \$a \"\$u/loki/api/v1/query_range?query=%7Bstream%3D%22app%22%7D\")
echo labels=\$(curl \$r \$a \$u/loki/api/v1/labels)
echo delete=\$(curl \$r \$a -X POST \"\$u/loki/api/v1/delete?query=%7Bstream%3D%22app%22%7D&start=0\")
echo rules=\$(curl \$r \$a \$u/prometheus/api/v1/rules)")
record access.app_cert_query_refused 403 "$(val "$P" query)"
record access.app_cert_labels_refused 403 "$(val "$P" labels)"
record access.app_cert_delete_refused 403 "$(val "$P" delete)"
record access.app_cert_rules_refused 403 "$(val "$P" rules)"

# --- ruler: a line past the gateway with a raw IBAN ------------------------------------------------
t_bypass=$(date +%s)
B=$(on alloy-gw-a "body='{\"streams\":[{\"stream\":{\"stream\":\"app\",\"tenant_id\":\"a\"},\"values\":[[\"'\$(date +%s%N)'\",\"cr-$R-bypass customer CH9300762011623852957\"]]}]}'
echo push=\$(curl --resolve obs-core-b.msp.internal:443:10.90.201.10 --cacert $ROOT -s -o /dev/null -m 10 -w %{http_code} --cert $T/app-tenant-a.crt --key $T/app-tenant-a.key -H 'Content-Type: application/json' -X POST --data \"\$body\" https://obs-core-b.msp.internal/loki/api/v1/push)")
record ruler.bypass_push_accepted 204 "$(val "$B" push)"
echo "    waiting for PIIScrubbingBypassDetected"
since="@$t_bypass"
pg=""; i=0
while [ $i -lt 24 ]; do
  pg=$(on obs-core-b "journalctl -q -t cloud-ref-pager --since $since -o cat | grep '^page ' | grep '\"alertname\": \"PIIScrubbingBypassDetected\"' | grep '\"status\": \"firing\"' | tail -1")
  [ -n "$pg" ] && break
  sleep 5; i=$((i + 1))
done
record ruler.alert_paged_for_tenant_a yes "$(printf '%s' "$pg" | grep -q '"tenant": "a"' && echo yes || echo "no (${pg:-nothing})")"
record ruler.page_fields_only "alertname runbook_url severity site starts_at status tenant" \
  "$(printf '%s' "$pg" | sed 's/^page //' | python3 -I -c 'import json,sys; print(" ".join(sorted(json.loads(sys.stdin.read()).keys())))' 2>/dev/null)"
record ruler.page_has_no_log_content 0 "$(printf '%s' "$pg" | grep -c 'CH93\|cr-')"
record ruler.page_within_90s yes "$([ $(( $(date +%s) - t_bypass )) -le 90 ] && [ -n "$pg" ] && echo yes || echo no)"
nb=$(on obs-core-b "journalctl -q -t cloud-ref-pager --since $since -o cat | grep PIIScrubbingBypassDetected | grep -c '\"tenant\": \"b\"'")
record ruler.no_alert_for_tenant_b 0 "${nb:-?}"

# --- deletion (loopback API), asserted with a retry loop --------------------------------------------
D=$(on obs-core-b "curl -s -o /dev/null -w %{http_code} -X POST -H 'X-Scope-OrgID: app-tenant-a' -G --data-urlencode 'query={stream=\"app\"} |= \"cr-$R-bypass\"' --data-urlencode start=$start http://127.0.0.1:3100/loki/api/v1/delete")
record deletion.request_accepted 204 "$D"
echo "    waiting for the deletion (cancel period 1 minute, compactor every minute)"
left=""; i=0; t_del=$(date +%s)
while [ $i -lt 40 ]; do
  left=$(on obs-core-b "curl -s -G -H 'X-Scope-OrgID: app-tenant-a' http://127.0.0.1:3100/loki/api/v1/query_range --data-urlencode 'query={stream=~\".+\"} |= \"cr-$R-bypass\"' --data-urlencode start=${start}000000000 --data-urlencode limit=100 | python3 -c 'import json,sys; print(sum(len(s[\"values\"]) for s in json.load(sys.stdin)[\"data\"][\"result\"]))'")
  [ "$left" = 0 ] && break
  sleep 10; i=$((i + 1))
done
record deletion.bypass_line_gone 0 "${left:-?}"
echo "        deleted after $(( $(date +%s) - t_del )) s"
kept=$(on obs-core-b "python3 /root/cr-v03-query.py $R $start /root/cr-v03-neg.json" | sed -n 's/^a_allow_present=//p')
record deletion.other_lines_kept 1 "${kept:-?}"
echo "    waiting for the alert to resolve"
rs=""; i=0
while [ $i -lt 40 ]; do
  rs=$(on obs-core-b "journalctl -q -t cloud-ref-pager --since $since -o cat | grep PIIScrubbingBypassDetected | grep '\"tenant\": \"a\"' | grep -c '\"status\": \"resolved\"'")
  [ "${rs:-0}" -ge 1 ] 2>/dev/null && break
  sleep 10; i=$((i + 1))
done
record deletion.alert_resolves yes "$([ "${rs:-0}" -ge 1 ] 2>/dev/null && echo yes || echo no)"
on obs-core-b "rm -f /root/cr-v03-query.py /root/cr-v03-neg.json" >/dev/null

printf '{"test":"v03","run":"%s","timestamp":"%s","checks":[%s],"pass":%s}\n' "$R" "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
