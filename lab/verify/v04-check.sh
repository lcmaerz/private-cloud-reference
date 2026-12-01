#!/usr/bin/env bash
# v04-check.sh: V-04, WAN partition (card obs-metrics).
#
#   lab/verify/v04-check.sh [hold|overflow|both]      default both
#
# Partition: on edge-gw-a a temporary table (inet cr_v04) drops the tunnel to edge-gw-b (UDP
# to/from edge-gw-b's endpoint address *and* port: the operator may share that address) and,
# inside wg0, everything to/from Site B's prefixes. A transient timer removes the table after
# 15 minutes whatever happens to this script.
#
# Every phase: the monitor's cloud-ref-site-a-to-b check goes down in < 90 s (Site A's /fail
# ping) while cloud-ref-site-a-alive and cloud-ref-site-b-alive stay up (partition, not
# outage); alloy-gw-a keeps running (same PID, no OOM kill); after healing, delivery is fresh
# again and the check is back up; app log lines written during the partition arrive (memory
# retries, 30-s backoff cap).
# hold (360 s, production queue): Site B pages SiteATelemetryStale locally; every partition
#   sample of a gateway series arrives late (the queue holds the backlog); the memory each
#   buffered sample costs is measured and projected to the full queue (must stay < 1 GiB).
# overflow (360 s, longer than the test WAL keepalive of 3 min plus a 1-min truncation cycle; -e
#   metrics_queue_test=true): the earliest partition samples arrive (the queue), the rest is
#   lost once truncation reaches unsent data (F-50), Alloy stays stable and drains; the
#   production queue is restored and checked.
# Writes evidence/v04-<timestamp>.json (local, gitignored). Pages the operator via ntfy (the
# to-b check goes down and up again, once per phase). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
phases=${1:-both}
[ "$phases" = both ] && phases="hold overflow"
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/v04-$stamp.json"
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
hc() { # -> "site-a-alive=up site-a-to-b=up site-b-alive=up" (read-only API key from the Keychain)
  security find-generic-password -s cloud-ref-deadman -a api-readonly -w 2>/dev/null | python3 -I -c '
import json, sys, urllib.request
k = sys.stdin.read().strip()
try:
    r = urllib.request.urlopen(urllib.request.Request("https://healthchecks.io/api/v3/checks/", headers={"X-Api-Key": k}), timeout=15)
    print(" ".join("%s=%s" % (c["name"].replace("cloud-ref-", ""), c["status"]) for c in sorted(json.load(r)["checks"], key=lambda c: c["name"]) if c["name"] != "cloud-ref-evidence"))
except Exception as e:
    print("api-error=%s" % type(e).__name__)'
}
age() { # newest alloy-gw-a sample on Site B, seconds
  on obs-core-b "curl -fsG http://127.0.0.1:9090/api/v1/query --data-urlencode 'query=time() - max(timestamp(up{site=\"a\", role=\"alloy_gw\"}))' | python3 -c 'import json,sys; r=json.load(sys.stdin)[\"data\"][\"result\"]; print(int(float(r[0][\"value\"][1])) if r else 9999)'"
}
alloy_pid() { on alloy-gw-a "systemctl show alloy -p MainPID --value"; }
alloy_rss_kb() { on alloy-gw-a "awk '/^VmRSS/ {print \$2}' /proc/\$(systemctl show alloy -p MainPID --value)/status"; }
samples_in() { on alloy-gw-a "curl -s 127.0.0.1:12345/metrics | awk '/^prometheus_remote_write_wal_samples_appended_total\\{/ && /prometheus.remote_write.obs/ {s += \$2} END {printf \"%d\", s}'"; }
wait_fresh() { # -> seconds waited until delivery <= 45 s (or "none")
  local s i a
  s=$(date +%s); i=0
  while [ $i -lt 60 ]; do a=$(age); [ "${a:-9999}" -le 45 ] && { echo $(( $(date +%s) - s )); return; }; pause 5; i=$((i + 1)); done
  echo none
}
wait_all_up() {
  local i st
  i=0
  while [ $i -lt 30 ]; do st=$(hc); [ "$st" = "paging=up site-a-alive=up site-a-to-b=up site-b-alive=up" ] && break; pause 10; i=$((i + 1)); done
  echo "$st"
}
cut() {
  on edge-gw-a "set -eu
peer=\$(wg show wg0 allowed-ips | awk '/10\\.90\\.254\\.2\\/32/ {print \$1}')
ep=\$(wg show wg0 endpoints | awk -v p=\"\$peer\" '\$1 == p {print \$2}')
ip=\${ep%:*}; port=\${ep##*:}
nft -f - <<EOF
table inet cr_v04 {
  chain v04_input {
    type filter hook input priority -10; policy accept;
    iifname \"eth0\" ip saddr \$ip udp sport \$port counter drop
    iifname \"wg0\" ip saddr { 10.90.254.2, 10.90.192.0/19 } counter drop
  }
  chain v04_forward {
    type filter hook forward priority -10; policy accept;
    iifname \"wg0\" ip saddr 10.90.192.0/19 counter drop
    oifname \"wg0\" ip daddr 10.90.192.0/19 counter drop
  }
  chain v04_output {
    type filter hook output priority -10; policy accept;
    oifname \"eth0\" ip daddr \$ip udp dport \$port counter drop
    oifname \"wg0\" ip daddr { 10.90.254.2, 10.90.192.0/19 } counter drop
  }
}
EOF
systemd-run --unit cloud-ref-v04-safety --on-active=900 /usr/sbin/nft delete table inet cr_v04 >/dev/null 2>&1 || true
echo ok" >/dev/null
}
heal() { on edge-gw-a "nft delete table inet cr_v04 2>/dev/null; systemctl stop cloud-ref-v04-safety.timer 2>/dev/null; true" >/dev/null; }
partition_samples() { # t0 t1 -> "first last count" (seconds after t0) of one gateway series
  on obs-core-b "curl -fsG http://127.0.0.1:9090/api/v1/query --data-urlencode 'query=up{site=\"a\", role=\"alloy_gw\", job=\"integrations/self\"}[40m]' | python3 -c '
import json, sys
v = json.load(sys.stdin)[\"data\"][\"result\"][0][\"values\"]
ts = [float(t) for t, _ in v if $1 + 20 <= float(t) <= $2 - 5]
print(int(min(ts) - $1) if ts else -1, int(max(ts) - $1) if ts else -1, len(ts))'"
}
mark() { # run index: one app log line on tenant-a-app-01
  on tenant-a-app-01 "printf '{\"level\":\"info\",\"service\":\"v04\",\"event_code\":\"partition\",\"request_id\":\"cr-v04-$1-$2\"}\n' | systemd-cat -t cloud-ref-app" >/dev/null
}

phase() { # name seconds
  local p=$1 part=$2 inplace run t0 t1 st pid0 rss0 in0 marks n peak dt down_at alive_ok stale w first last cnt exp got i buffered per full cap
  run=$(date -u +%H%M%S)
  echo "==> V-04 phase $p (${part} s partition)"
  if [ "$p" = overflow ]; then
    ansible-playbook playbooks/obs.yml --limit alloy-gw-a -e metrics_queue_test=true >/dev/null 2>&1
    record "$p.test_queue_applied" yes "$(on alloy-gw-a "grep -qE '^ +capacity += 200\$' /etc/alloy/config.alloy && echo yes || echo no")"
  fi
  w=$(wait_fresh)
  record "$p.before.delivery_fresh" yes "$([ "$w" != none ] && echo yes || echo no)"
  record "$p.before.monitor_all_up" "paging=up site-a-alive=up site-a-to-b=up site-b-alive=up" "$(wait_all_up)"
  pid0=$(alloy_pid); rss0=$(alloy_rss_kb); in0=$(samples_in)

  t0=$(date +%s)
  cut
  inplace=$(on edge-gw-a "nft list table inet cr_v04 >/dev/null 2>&1 && ! ping -c2 -W2 10.90.254.2 >/dev/null 2>&1 && echo yes || echo no")
  record "$p.partition.in_place" yes "$inplace"
  if [ "$inplace" != yes ]; then
    echo "==> partition not in place: aborting"
    heal; ansible-playbook playbooks/obs.yml --limit alloy-gw-a >/dev/null 2>&1
    return 1
  fi
  marks=1; mark "$run" 01

  down_at=""; alive_ok=yes; i=0
  while [ $i -lt 40 ]; do
    st=$(hc)
    case "$st" in *site-a-alive=up*site-b-alive=up*) ;; *) alive_ok="no ($st)" ;; esac
    if echo "$st" | grep -q 'site-a-to-b=down'; then down_at=$(date +%s); break; fi
    pause 5; i=$((i + 1))
  done
  if [ -n "$down_at" ]; then dt=$((down_at - t0)); else dt=none; fi
  note "$p: to-b down after ${dt} s"
  record "$p.partition.to_b_down_under_90s" yes "$([ "$dt" != none ] && [ "$dt" -lt 90 ] && echo yes || echo "no (${dt})")"

  peak=$rss0; n=2
  while [ $(( $(date +%s) - t0 )) -lt "$part" ]; do
    w=$(alloy_rss_kb); [ "${w:-0}" -gt "$peak" ] && peak=$w
    case "$(hc)" in *site-a-alive=up*site-b-alive=up*) ;; *) alive_ok=no ;; esac
    if [ $(( $(date +%s) - t0 )) -gt $(( n * 90 - 60 )) ]; then mark "$run" "$(printf '%02d' $n)"; marks=$((marks + 1)); n=$((n + 1)); fi
    pause 15
  done
  record "$p.partition.alive_checks_up_throughout" yes "$alive_ok"
  if [ "$p" = hold ]; then
    stale=$(on obs-core-b "journalctl -q -t cloud-ref-pager --since @$t0 -o cat | grep -c '\"alertname\": \"SiteATelemetryStale\".*\"status\": \"firing\"'")
    record "$p.partition.site_b_pages_SiteATelemetryStale" yes "$([ "${stale:-0}" -ge 1 ] && echo yes || echo no)"
  fi
  buffered=$(( $(samples_in) - in0 ))

  t1=$(date +%s)
  heal
  w=$(wait_fresh)
  note "$p: delivery fresh again ${w} s after healing"
  record "$p.heal.delivery_fresh_under_300s" yes "$([ "$w" != none ] && [ "$w" -lt 300 ] && echo yes || echo "no ($w)")"
  i=0; st=""
  while [ $i -lt 30 ]; do st=$(hc); echo "$st" | grep -q 'site-a-to-b=up' && break; pause 10; i=$((i + 1)); done
  record "$p.heal.to_b_up_again" yes "$(echo "$st" | grep -q 'site-a-to-b=up' && echo yes || echo no)"
  i=0; got=0
  while [ $i -lt 24 ]; do
    got=$(on obs-core-b "curl -fsG -H 'X-Scope-OrgID: app-tenant-a' http://127.0.0.1:3100/loki/api/v1/query_range --data-urlencode 'query={stream=\"app\"} |= \"cr-v04-$run-\"' --data-urlencode start=$(( t0 - 60 ))000000000 --data-urlencode limit=1000 | python3 -c 'import json,sys; print(sum(len(s[\"values\"]) for s in json.load(sys.stdin)[\"data\"][\"result\"]))'")
    [ "${got:-0}" -ge "$marks" ] && break
    pause 5; i=$((i + 1))
  done
  note "$p: log lines written during the partition ${marks}, arrived ${got}, $(( $(date +%s) - t1 )) s after healing"
  record "$p.logs.partition_lines_delivered" "$marks" "${got:-0}"
  pause 30   # late samples land

  read -r first last cnt <<EOF
$(partition_samples "$t0" "$t1")
EOF
  exp=$(( (t1 - t0 - 25) / 15 ))
  note "$p: partition samples of one gateway series in Prometheus: ${cnt} of ~${exp} (first +${first} s, last +${last} s); ${buffered} samples entered the queue during the partition"
  if [ "$p" = hold ]; then
    record "$p.recovery.all_partition_samples_delivered" yes "$([ "${cnt:-0}" -ge $(( exp - 1 )) ] && echo yes || echo "no (${cnt} of ${exp})")"
    cap=$(on alloy-gw-a "grep -E '^ +capacity +=' /etc/alloy/config.alloy | awk '{print \$3}'")
    per=$(python3 -I -c "import sys; d=max(0, int(sys.argv[1]) - int(sys.argv[2])) * 1024; print('%.0f' % (d / max(1, int(sys.argv[3]))))" "$peak" "$rss0" "$buffered")
    full=$(python3 -I -c "import sys; print(int(int(sys.argv[1]) * int(sys.argv[2]) * 2 / 1048576))" "$per" "${cap:-0}")
    note "$p: Alloy RSS $(( rss0 / 1024 )) -> $(( peak / 1024 )) MiB, ~${per} B per buffered sample, full queue (2 x ${cap}) ~${full} MiB on top"
    record "$p.memory.full_queue_projection_under_1GiB" yes "$([ "$full" -lt 1024 ] && echo yes || echo "no (${full} MiB)")"
  else
    record "$p.recovery.earliest_partition_samples_delivered" yes "$([ "${first:--1}" -ge 0 ] && [ "${first}" -le 45 ] && echo yes || echo "no (first +${first})")"
    record "$p.recovery.overflow_lost" yes "$([ "${cnt:-0}" -le $(( exp / 2 )) ] && echo yes || echo "no (${cnt} of ${exp})")"
  fi
  record "$p.alloy.same_process" "$pid0" "$(alloy_pid)"
  record "$p.alloy.no_oom_kill" 0 "$(on alloy-gw-a "journalctl -k --since @$t0 -q | grep -ci 'out of memory\\|oom-kill'")"
  if [ "$p" = overflow ]; then
    ansible-playbook playbooks/obs.yml --limit alloy-gw-a >/dev/null 2>&1
    record "$p.restore.production_queue" yes "$(on alloy-gw-a "grep -qE '^ +capacity += 45000\$' /etc/alloy/config.alloy && echo yes || echo no")"
  fi
}

for p in $phases; do
  case "$p" in
    hold) phase hold 360 || break ;;
    overflow) phase overflow 360 || break ;;
    *) echo "unknown phase $p"; exit 2 ;;
  esac
done

printf '{"test":"v04","timestamp":"%s","phases":"%s","notes":"%s","checks":[%s],"pass":%s}\n' "$ts" "$phases" "$(json_escape "${notes# }")" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
