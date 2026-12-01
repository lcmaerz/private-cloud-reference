#!/usr/bin/env bash
# alert-paging-check.sh: Alertmanager pages the operator through ntfy (card alert-paging).
#
#   lab/verify/alert-paging-check.sh
#
# Setup (ntfy-selfhost): the pager token is root 0600 on obs-core-b only, equal to the Keychain
# copy, and reaches the pager sink (a dynamic user) as a systemd credential; obs-core-b reaches
# the ntfy box only with the pinned certificate, an unpinned client is refused, anonymous
# publishes are refused. Drill, read back from the box's topic over the tailnet as the
# read-only phone user (lab/verify/ntfy-poll.sh):
#  1. a synthetic alert with extra labels and an annotation carrying leak markers (and a test
#     IBAN) pages FIRING within 60 s with alert name, severity, site, tenant and runbook URL,
#     and none of the extra content; exactly one journal page line (no duplicates);
#  2. resolving it pages "resolved" at low priority;
#  3. the real path: /tmp/canary on tenant-b-app-01 pages CanaryAuditWatch and CanaryYaraHit
#     for tenant b within 90 s;
#  4. the token never appears in obs-core-b's journal.
# Pushes to your ntfy topic (the drill's pages are marked CloudRefPagingDrill / canary).
# Writes evidence/alert-paging-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
run=$(date -u +%H%M%S)
mkdir -p evidence
out="evidence/alert-paging-$stamp.json"
json_escape() { printf '%s' "$1" | tr -d '\r' | tr '\n' ' ' | sed 's/\\/\\\\/g; s/"/\\"/g'; }
checks=""
all_pass=true
notes=""
record() { # name expected actual
  pass=false
  [ "$2" = "$3" ] && pass=true
  [ -n "$checks" ] && checks="$checks,"
  checks="$checks{\"name\":\"$1\",\"expected\":\"$(json_escape "$2")\",\"actual\":\"$(json_escape "$3")\",\"pass\":$pass}"
  if [ "$pass" = true ]; then printf '  PASS  %s\n' "$1"; else printf '  FAIL  %s (expected %s, got %s)\n' "$1" "$2" "$3"; all_pass=false; fi
}
note() { notes="$notes $1;"; printf '        %s\n' "$1"; }
on() { # inventory host, script -> stdout (root)
  ansible "$1" -b -m ansible.builtin.shell -a "$2" -o </dev/null 2>/dev/null \
    | sed -n 's/^[^|]* | [A-Z]* | rc=[0-9]* | (stdout) //p' | sed 's/\\n/\n/g' | sed 's/ (stderr) .*//'
}
pause() { python3 -I -c 'import sys, time; time.sleep(float(sys.argv[1]))' "$1"; }
# Messages on the topic since $1 (epoch) -> one JSON object per line (the topic stays off argv).
ntfy_poll() {
  "$here/ntfy-poll.sh" "$1"
}
# First message whose title equals $2 since $1 -> "time priority title|message" (or empty)
find_msg() {
  ntfy_poll "$1" | CR_T="$2" python3 -I -c '
import json, os, sys
for l in sys.stdin:
    try: m = json.loads(l)
    except ValueError: continue
    if m.get("event") == "message" and m.get("title") == os.environ["CR_T"]:
        print(m["time"], m.get("priority", 3), json.dumps(m, sort_keys=True)); break'
}
wait_msg() { # since title tries -> line
  local i=0 m=""
  while [ $i -lt "$3" ]; do m=$(find_msg "$1" "$2"); [ -n "$m" ] && break; pause 3; i=$((i + 1)); done
  printf '%s' "$m"
}
am_post() { # json array of alerts -> Alertmanager on obs-core-b's loopback
  on obs-core-b "curl -fsS -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '$1' http://127.0.0.1:9093/api/v2/alerts"
}

echo "==> Setup"
box_ip=$(sed -n 's/^NTFY_PUBLIC_IP=//p' .env)
record "token.root_0600_dir_0700" "root 600 700" "$(on obs-core-b "echo \$(stat -c '%U %a' /etc/cloud-ref/ntfy/token) \$(stat -c '%a' /etc/cloud-ref/ntfy)")"
record "token.matches_keychain" yes "$(security find-generic-password -s cloud-ref-ntfy -a pager-token -w 2>/dev/null | tr -d '\n' | shasum -a 256 | cut -c1-64 | { read -r h; on obs-core-b "[ \"\$(tr -d '\\n' < /etc/cloud-ref/ntfy/token | sha256sum | cut -c1-64)\" = '$h' ] && echo yes || echo no"; })"
record "sink.credential_not_in_unit_or_argv" yes "$(on obs-core-b "t=\$(cat /etc/cloud-ref/ntfy/token); ! systemctl cat cloud-ref-pager-sink | grep -qF \"\$t\" && ! tr '\\0' ' ' < /proc/\$(systemctl show cloud-ref-pager-sink -p MainPID --value)/cmdline | grep -qF \"\$t\" && echo yes || echo no")"
record "sink.runs_as_dynamic_user" yes "$(on obs-core-b "u=\$(ps -o user= -p \$(systemctl show cloud-ref-pager-sink -p MainPID --value)); [ \"\$u\" != root ] && echo yes || echo \"no (\$u)\"")"
record "pin.cert_is_the_box_cert" yes "$(on obs-core-b "openssl x509 -in /etc/cloud-ref/ntfy/ca.crt -noout -fingerprint -sha256" | cut -d= -f2 | { read -r f; [ "$f" = "$(openssl x509 -in lab/workstation/ntfy/ca.crt -noout -fingerprint -sha256 | cut -d= -f2)" ] && echo yes || echo no; })"
record "pin.obs_core_reaches_box_verified" 200 "$(on obs-core-b "curl -s -o /dev/null -m 10 --cacert /etc/cloud-ref/ntfy/ca.crt --resolve cloud-ref-ntfy:8443:$box_ip -w '%{http_code}' https://cloud-ref-ntfy:8443/v1/health")"
record "pin.wrong_cert_refused" no "$(on obs-core-b "curl -s -o /dev/null -m 10 --resolve cloud-ref-ntfy:8443:$box_ip https://cloud-ref-ntfy:8443/v1/health && echo yes || echo no")"
record "box.anonymous_publish_refused" 403 "$(on obs-core-b "curl -s -o /dev/null -m 10 --cacert /etc/cloud-ref/ntfy/ca.crt --resolve cloud-ref-ntfy:8443:$box_ip -w '%{http_code}' -d x https://cloud-ref-ntfy:8443/cloud-ref-alerts")"
c0=$(on edge-gw-b "nft list counter inet msp-edge ntfy_b | awk '/packets/ {print \$2}'")

echo "==> 1. Synthetic alert: paging fields only"
t0=$(date +%s)
leak="cr-leak-$run"
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
end=$(date -u -v+15M +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+15 min' +%Y-%m-%dT%H:%M:%SZ)
alert='{"labels":{"alertname":"CloudRefPagingDrill","severity":"warning","site":"b","tenant":"a","drill_run":"'$run'","secret_label":"'$leak'"},"annotations":{"runbook_url":"https://runbooks.msp.internal/paging-drill","description":"'$leak' IBAN CH9300762011623852957"},"startsAt":"'$now'","endsAt":"__END__"}'
record "am.alert_accepted" 200 "$(am_post "[${alert/__END__/$end}]")"
m=$(wait_msg "$t0" "FIRING: CloudRefPagingDrill" 30)
if [ -n "$m" ]; then dt=$(( ${m%% *} - t0 )); else dt=none; fi
note "FIRING page after ${dt} s"
record "drill.firing_paged_under_60s" yes "$([ "$dt" != none ] && [ "$dt" -lt 60 ] && echo yes || echo "no ($dt)")"
body=$(printf '%s' "$m" | cut -d' ' -f3-)
record "drill.message_fields" yes "$(printf '%s' "$body" | CR_R="$run" python3 -I -c '
import json, sys
m = json.loads(sys.stdin.read() or "{}")
ok = m.get("message") == "severity=warning site=b tenant=a\nrunbook: https://runbooks.msp.internal/paging-drill" and m.get("priority") == 4
print("yes" if ok else "no (%r)" % m.get("message"))')"
record "drill.no_extra_content" 0 "$(printf '%s' "$body" | grep -c -e "$leak" -e 'CH93' -e 'drill_run' -e 'secret_label' -e 'description')"
pause 5
record "drill.one_journal_line" 1 "$(on obs-core-b "journalctl -q -t cloud-ref-pager --since @$t0 -o cat | grep -c '^page .*\"alertname\": \"CloudRefPagingDrill\".*\"status\": \"firing\"'")"
record "drill.journal_has_no_extra_content" 0 "$(on obs-core-b "journalctl -q -t cloud-ref-pager --since @$t0 -o cat | grep -c -e '$leak' -e CH93")"

echo "==> 2. Resolved"
t1=$(date +%s)
record "am.resolve_accepted" 200 "$(am_post "[${alert/__END__/$(date -u +%Y-%m-%dT%H:%M:%SZ)}]")"
m=$(wait_msg "$t1" "resolved: CloudRefPagingDrill" 50)
if [ -n "$m" ]; then dt=$(( ${m%% *} - t1 )); else dt=none; fi
note "resolved page after ${dt} s (Alertmanager group_interval 1 m)"
record "drill.resolved_paged" yes "$([ "$dt" != none ] && echo yes || echo no)"
record "drill.resolved_low_priority" 2 "$(printf '%s' "$m" | awk '{print $2}')"

echo "==> 3. Real path: canary on tenant-b-app-01"
i=0; act=1
while [ $i -lt 30 ]; do
  act=$(on obs-core-b "curl -s 'http://127.0.0.1:9093/api/v2/alerts?active=true&filter=tenant%3D%22b%22' | python3 -c 'import json,sys; print(sum(1 for a in json.load(sys.stdin) if a[\"labels\"][\"alertname\"].startswith(\"Canary\")))'")
  [ "$act" = 0 ] && break
  pause 10; i=$((i + 1))
done
record "canary.none_active_before" 0 "${act:-?}"
t2=$(date +%s)
on tenant-b-app-01 "printf 'CLOUD-REF-CANARY-7f3a91\n' > /tmp/canary" >/dev/null
for a in CanaryAuditWatch CanaryYaraHit; do
  m=$(wait_msg "$t2" "FIRING: $a" 30)
  if [ -n "$m" ]; then dt=$(( ${m%% *} - t2 )); else dt=none; fi
  note "$a page after ${dt} s"
  record "canary.${a}_paged_under_90s" yes "$([ "$dt" != none ] && [ "$dt" -lt 90 ] && echo yes || echo "no ($dt)")"
  record "canary.${a}_tenant_b_critical" "5 tenant=b" "$(printf '%s' "$m" | python3 -I -c 'import json,sys; l=sys.stdin.read(); p=l.split(" ",2); m=json.loads(p[2]) if len(p)>2 else {}; print(m.get("priority"), "tenant=b" if "tenant=b" in m.get("message","") else "?")')"
done
on tenant-b-app-01 "rm -f /tmp/canary" >/dev/null

echo "==> 4. Hygiene"
record "journal.no_token" 0 "$(on obs-core-b "journalctl -q --since @$t0 -o cat | grep -cF -f /etc/cloud-ref/ntfy/token")"
record "sink.no_delivery_failures" 0 "$(on obs-core-b "journalctl -q -t cloud-ref-pager --since @$t0 -o cat | grep -c 'ntfy delivery failed'")"
c1=$(on edge-gw-b "nft list counter inet msp-edge ntfy_b | awk '/packets/ {print \$2}'")
record "edge.ntfy_b_counter_rose" yes "$([ "${c1:-0}" -gt "${c0:-0}" ] && echo yes || echo no)"

printf '{"test":"alert-paging","timestamp":"%s","notes":"%s","checks":[%s],"pass":%s}\n' "$ts" "$(json_escape "${notes# }")" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
