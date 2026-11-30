#!/usr/bin/env bash
# paging-health-check.sh: is a dead paging channel noticed? (card paging-health)
#
#   lab/verify/paging-health-check.sh
#
# Setup: the paging check's ping URL is root 0600 on obs-core-b only; the probe timer runs and
# its last runs passed; a forced round trip publishes a priority-1 "probe" message that is
# readable on the topic; the monitor's four checks are up.
# Break: on edge-gw-b a temporary table (inet cr_paging) drops obs-core-b's traffic to ntfy.sh's
# pinned addresses (nothing else; a transient timer removes it after 10 minutes). Expected:
# cloud-ref-paging goes down within 150 s (it pages by email) while the three dead-man checks
# stay up; a real alert raised meanwhile fails delivery (logged, 503 to Alertmanager).
# Heal: Alertmanager's retry delivers that alert to the topic late; the sink's state recovers;
# cloud-ref-paging is up again. Pages you: one probe message, the drill alert (late) and its
# resolution on ntfy, plus the cloud-ref-paging down/up emails.
# Writes evidence/paging-health-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo"
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
run=$(date -u +%H%M%S)
mkdir -p evidence
out="evidence/paging-health-$stamp.json"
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
hc() { # -> "paging=up site-a-alive=up site-a-to-b=up site-b-alive=up"
  security find-generic-password -s cloud-ref-deadman -a api-readonly -w 2>/dev/null | python3 -I -c '
import json, sys, urllib.request
k = sys.stdin.read().strip()
try:
    r = urllib.request.urlopen(urllib.request.Request("https://healthchecks.io/api/v3/checks/", headers={"X-Api-Key": k}), timeout=15)
    print(" ".join("%s=%s" % (c["name"].replace("cloud-ref-", ""), c["status"]) for c in sorted(json.load(r)["checks"], key=lambda c: c["name"])))
except Exception as e:
    print("api-error=%s" % type(e).__name__)'
}
hc_status() { hc | tr ' ' '\n' | sed -n "s/^$1=//p"; }
ntfy_find() { # since title-or-tag -> "time priority" of the first match on the topic
  security find-generic-password -s cloud-ref-ntfy -a topic -w 2>/dev/null \
    | python3 -I -c 'import sys; print("url = \"https://ntfy.sh/%s/json?poll=1&since=%s\"" % (sys.stdin.read().strip(), sys.argv[1]))' "$1" \
    | curl -fsS -m 20 -K - 2>/dev/null | CR_T="$2" python3 -I -c '
import json, os, sys
for l in sys.stdin:
    try: m = json.loads(l)
    except ValueError: continue
    if m.get("event") == "message" and (m.get("title") == os.environ["CR_T"] or os.environ["CR_T"] in m.get("tags", [])):
        print(m["time"], m.get("priority", 3)); break'
}
am_post() { on obs-core-b "curl -fsS -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '$1' http://127.0.0.1:9093/api/v2/alerts"; }
heal() { on edge-gw-b "nft delete table inet cr_paging 2>/dev/null; systemctl stop cloud-ref-paging-safety.timer 2>/dev/null; true" >/dev/null; }

echo "==> Setup"
record "url.root_0600" "root 600" "$(on obs-core-b "stat -c '%U %a' /etc/cloud-ref/deadman/paging.url")"
record "probe.timer_active" active "$(on obs-core-b "systemctl is-active cloud-ref-paging-probe.timer")"
t=$(date +%s)
record "probe.round_trip_now" yes "$(on obs-core-b "/usr/local/sbin/cloud-ref-paging-probe --round-trip 2>&1 | grep -q '^round trip ok' && echo yes || echo no")"
m=$(ntfy_find "$((t - 5))" probe)
record "probe.message_on_topic_priority_1" 1 "$(printf '%s' "$m" | awk '{print $2}')"
record "probe.last_timer_run_passed" 0 "$(on obs-core-b "systemctl start cloud-ref-paging-probe.service; systemctl show cloud-ref-paging-probe.service -p ExecMainStatus --value")"
i=0; st=""
while [ $i -lt 20 ]; do st=$(hc); [ "$st" = "paging=up site-a-alive=up site-a-to-b=up site-b-alive=up" ] && break; pause 10; i=$((i + 1)); done
record "monitor.all_up_before" "paging=up site-a-alive=up site-a-to-b=up site-b-alive=up" "$st"

echo "==> Break: obs-core-b cannot reach ntfy.sh"
ips=$(python3 -I -c 'import re,sys; print(", ".join(re.search(r"ntfy_ips: \[(.*)\]", open(sys.argv[1]).read()).group(1).replace(" ", "").split(",")))' playbooks/vars/deadman.yml)
t0=$(date +%s)
on edge-gw-b "nft -f - <<'EOF'
table inet cr_paging {
  chain cut {
    type filter hook forward priority -10; policy accept;
    ip saddr 10.90.201.10 ip daddr { $ips } counter drop
  }
}
EOF
systemd-run --unit cloud-ref-paging-safety --on-active=600 /usr/sbin/nft delete table inet cr_paging >/dev/null 2>&1 || true" >/dev/null
inplace=$(on obs-core-b "curl -s -o /dev/null -m 6 --resolve ntfy.sh:443:${ips%%,*} https://ntfy.sh/v1/health && echo no || echo yes")
record "break.in_place" yes "$inplace"
if [ "$inplace" != yes ]; then heal; echo "==> cut not in place: aborting"; exit 1; fi
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
end=$(date -u -v+20M +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+20 min' +%Y-%m-%dT%H:%M:%SZ)
alert='{"labels":{"alertname":"CloudRefPagingHealthDrill","severity":"warning","site":"b","tenant":"a","drill_run":"'$run'"},"annotations":{"runbook_url":"https://runbooks.msp.internal/paging-drill"},"startsAt":"'$now'","endsAt":"__END__"}'
record "break.alert_raised" 200 "$(am_post "[${alert/__END__/$end}]")"
down=""; i=0; alive=yes
while [ $i -lt 40 ]; do
  st=$(hc)
  case "$st" in *site-a-alive=up*site-a-to-b=up*site-b-alive=up*) ;; *) alive="no ($st)" ;; esac
  if echo "$st" | grep -q 'paging=down'; then down=$(( $(date +%s) - t0 )); break; fi
  pause 5; i=$((i + 1))
done
note "cloud-ref-paging down after ${down:-none} s"
record "break.paging_down_under_150s" yes "$([ -n "$down" ] && [ "$down" -lt 150 ] && echo yes || echo "no (${down:-none})")"
record "break.dead_man_checks_stay_up" yes "$alive"
record "break.real_delivery_failed_logged" yes "$(on obs-core-b "journalctl -q -t cloud-ref-pager --since @$t0 -o cat | grep -q 'ntfy delivery failed' && echo yes || echo no")"
record "break.probe_names_reason" yes "$(on obs-core-b "journalctl -q -t cloud-ref-paging-probe --since @$t0 -o cat | grep -q 'paging channel FAILED: health endpoint' && echo yes || echo no")"
record "break.counter_drops" yes "$(on edge-gw-b "nft list table inet cr_paging | awk '/packets/ {print (\$3 > 0) ? \"yes\" : \"no\"; exit}'")"

echo "==> Heal"
t1=$(date +%s)
heal
record "heal.table_removed" no "$(on edge-gw-b "nft list table inet cr_paging >/dev/null 2>&1 && echo yes || echo no")"
m=""; i=0
while [ $i -lt 40 ]; do m=$(ntfy_find "$t0" "FIRING: CloudRefPagingHealthDrill"); [ -n "$m" ] && break; pause 5; i=$((i + 1)); done
if [ -n "$m" ]; then dt=$(( ${m%% *} - t1 )); else dt=none; fi
note "the alert raised during the cut reached the topic ${dt} s after healing (Alertmanager retry)"
record "heal.failed_alert_delivered_late" yes "$([ "$dt" != none ] && echo yes || echo no)"
up=""; i=0
while [ $i -lt 40 ]; do [ "$(hc_status paging)" = up ] && { up=$(( $(date +%s) - t1 )); break; }; pause 5; i=$((i + 1)); done
note "cloud-ref-paging up again ${up:-never} s after healing"
record "heal.paging_up_again" yes "$([ -n "$up" ] && echo yes || echo no)"
record "heal.sink_state_recovered" yes "$(on obs-core-b "python3 -I -c 'import json; s=json.load(open(\"/var/lib/cloud-ref-pager-sink/delivery.json\")); print(\"yes\" if s.get(\"last_ok\",0) > s.get(\"last_fail\",0) else \"no\")'")"
record "heal.resolve_accepted" 200 "$(am_post "[${alert/__END__/$(date -u +%Y-%m-%dT%H:%M:%SZ)}]")"
record "monitor.all_up_after" "paging=up site-a-alive=up site-a-to-b=up site-b-alive=up" "$(hc)"

printf '{"test":"paging-health","timestamp":"%s","notes":"%s","checks":[%s],"pass":%s}\n' "$ts" "$(json_escape "${notes# }")" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
