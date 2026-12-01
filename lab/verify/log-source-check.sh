#!/usr/bin/env bash
# log-source-check.sh: an agent that cannot read a log source pages (F-56).
#
#   lab/verify/log-source-check.sh
#
# Every tenant agent exports whether the alloy user can read each source (audit log, yara log,
# journal) and its own read position per file; both arrive with the gateway's tenant labels, the
# rules LogSourceUnreadable and LogSourceLagging are loaded, nothing lags now.
# Drill (the F-56 failure): tenant-b-app-01's audit.log becomes root-only as after a rotation by
# an auditd with a stale log_group; LogSourceUnreadable must page through ntfy for tenant b
# within 3 minutes; the file is restored (also on interrupt) and the alert resolves.
# Writes evidence/log-source-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/log-source-$stamp.json"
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
pq() { # PromQL on obs-core-b -> "labels value" lines
  on obs-core-b "curl -fsG http://127.0.0.1:9090/api/v1/query --data-urlencode 'query=$1' | python3 -c 'import json,sys; [print(\",\".join(\"%s=%s\" % kv for kv in sorted(r[\"metric\"].items())), r[\"value\"][1]) for r in json.load(sys.stdin)[\"data\"][\"result\"]]'"
}

echo "==> Signals"
for t in a b; do
  record "tenant_$t.sources_readable" "/var/log/audit/audit.log=1 /var/log/cloud-ref/yara.log=1 journal=1" \
    "$(pq "cloud_ref_log_source_readable{tenant_id=\"$t\"}" | sed -n 's/.*,source=\([^,]*\),.* \([01]\)$/\1=\2/p' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
  record "tenant_$t.read_position_exported" 2 "$(pq "count(loki_source_file_read_bytes_total{tenant_id=\"$t\"})" | awk '{print $NF}')"
done
record "rules.loaded" "LogSourceLagging LogSourceUnreadable" "$(on obs-core-b "curl -s 127.0.0.1:9090/api/v1/rules | python3 -c 'import json,sys; print(\" \".join(sorted({r[\"name\"] for g in json.load(sys.stdin)[\"data\"][\"groups\"] for r in g[\"rules\"] if r[\"name\"].startswith(\"LogSource\")})))'")"
record "nothing_lags_now" "" "$(pq 'max by (instance, path) (loki_source_file_file_bytes_total - loki_source_file_read_bytes_total) > 1048576')"
record "no_alert_now" "" "$(pq 'ALERTS{alertname=~"LogSource.*", alertstate="firing"}')"

echo "==> Drill: tenant B's audit log becomes root-only"
t0=$(date +%s)
on tenant-b-app-01 "chgrp root /var/log/audit/audit.log && chmod 0600 /var/log/audit/audit.log" >/dev/null
trap 'on tenant-b-app-01 "chgrp alloy /var/log/audit/audit.log; chmod 0640 /var/log/audit/audit.log" >/dev/null' EXIT INT TERM
echo "    waiting for the page (textfile 15 s, scrape 30 s, 1 min pending)"
i=0; m=""
while [ $i -lt 24 ]; do
  m=$("$here/ntfy-poll.sh" "$t0" | python3 -I -c '
import json, sys
for l in sys.stdin:
    try: m = json.loads(l)
    except ValueError: continue
    if m.get("title") == "FIRING: LogSourceUnreadable" and "tenant=b" in m.get("message", ""):
        print(m["time"], m.get("priority")); break')
  [ -n "$m" ] && break
  [ $((i % 3)) -eq 2 ] && echo "    ... $(( $(date +%s) - t0 )) s, no page yet"
  pause 10; i=$((i + 1))
done
dt=none; [ -n "$m" ] && dt=$(( ${m%% *} - t0 ))
note "LogSourceUnreadable for tenant b paged after ${dt} s"
record "drill.paged_under_3min" yes "$([ "$dt" != none ] && [ "$dt" -lt 180 ] && echo yes || echo "no ($dt)")"
record "drill.critical_priority" 5 "$(printf '%s' "$m" | awk '{print $2}')"
on tenant-b-app-01 "chgrp alloy /var/log/audit/audit.log; chmod 0640 /var/log/audit/audit.log" >/dev/null
trap - EXIT INT TERM
echo "    restored; waiting for the alert to resolve"
i=0; st=""
while [ $i -lt 30 ]; do st=$(pq 'ALERTS{alertname="LogSourceUnreadable", alertstate="firing"}'); [ -z "$st" ] && break; pause 10; i=$((i + 1)); done
record "drill.alert_resolves" "" "$st"
record "drill.readable_again" 1 "$(pq 'cloud_ref_log_source_readable{tenant_id="b", source="/var/log/audit/audit.log"}' | awk '{print $NF}')"

printf '{"test":"log-source","timestamp":"%s","notes":"%s","checks":[%s],"pass":%s}\n' "$ts" "$(json_escape "${notes# }")" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
