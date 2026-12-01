#!/usr/bin/env bash
# v05-check.sh: V-05, detection-pipeline canary (card v03-v05).
#
#   lab/verify/v05-check.sh
#
# Tests the path, not detection quality: on each tenant VM the canary string is written to
# /tmp/canary, which both the auditd watch (key cloud-ref-canary) and the yara rule
# (cloud_ref_canary) catch. Both alerts (CanaryAuditWatch, CanaryYaraHit) must reach
# Alertmanager and the pager sink for that tenant within 60 s of the write, and the page
# carries only alert name, severity, site, tenant and runbook URL. Before each tenant the drill
# waits until no canary alert of that tenant is active (earlier runs resolve after ~1 minute).
# Writes evidence/v05-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/v05-$stamp.json"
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
on() { # inventory host, script -> stdout (root)
  ansible "$1" -b -m ansible.builtin.shell -a "$2" -o </dev/null 2>/dev/null \
    | sed -n 's/^[^|]* | [A-Z]* | rc=[0-9]* | (stdout) //p' | sed 's/\\n/\n/g' | sed 's/ (stderr) .*//'
}
echo "==> V-05 detection-pipeline canary"
lat=""
for t in a b; do
  # No canary alert of this tenant may still be active (Alertmanager API on loopback).
  i=0; act=1
  while [ $i -lt 30 ]; do
    act=$(on obs-core-b "curl -s 'http://127.0.0.1:9093/api/v2/alerts?active=true&filter=tenant%3D%22$t%22' | python3 -c 'import json,sys; print(sum(1 for a in json.load(sys.stdin) if a[\"labels\"][\"alertname\"].startswith(\"Canary\")))'")
    [ "$act" = 0 ] && break
    sleep 10; i=$((i + 1))
  done
  record "tenant_$t.no_canary_alert_before" 0 "${act:-?}"
  # Write the canary; t0 is the tenant's clock (NTP from its gateway, like obs-core-b's).
  t0=$(on "tenant-$t-app-01" "printf 'CLOUD-REF-CANARY-7f3a91\n' > /tmp/canary; date +%s.%N")
  echo "    tenant $t: canary written, waiting for the pages"
  for alert in CanaryAuditWatch CanaryYaraHit; do
    pg=""; i=0
    while [ $i -lt 45 ]; do
      pg=$(on obs-core-b "journalctl -q -t cloud-ref-pager --since @${t0%.*} -o json | python3 -c '
import json, sys
for l in sys.stdin:
    e = json.loads(l); m = e.get(\"MESSAGE\", \"\")
    if not m.startswith(\"page \"): continue
    p = json.loads(m[5:])
    if p[\"alertname\"] == \"$alert\" and p[\"tenant\"] == \"$t\" and p[\"status\"] == \"firing\":
        print(int(e[\"__REALTIME_TIMESTAMP\"]) / 1e6, \" \".join(sorted(p.keys()))); break'")
      [ -n "$pg" ] && break
      sleep 2; i=$((i + 1))
    done
    if [ -n "$pg" ]; then
      secs=$(python3 -I -c "import sys; print('%.1f' % (float(sys.argv[1]) - float(sys.argv[2])))" "${pg%% *}" "$t0")
    else
      secs=none
    fi
    echo "        $alert tenant $t: ${secs} s"
    lat="$lat $alert/$t=$secs"
    record "tenant_$t.${alert}_paged_under_60s" yes "$(python3 -I -c "import sys; s=sys.argv[1]; print('yes' if s != 'none' and float(s) < 60 else 'no (%s s)' % s)" "$secs")"
    record "tenant_$t.${alert}_page_fields_only" "alertname runbook_url severity site starts_at status tenant" "${pg#* }"
  done
  on "tenant-$t-app-01" "rm -f /tmp/canary" >/dev/null
done

printf '{"test":"v05","timestamp":"%s","latencies":"%s","checks":[%s],"pass":%s}\n' "$ts" "$(json_escape "${lat# }")" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
