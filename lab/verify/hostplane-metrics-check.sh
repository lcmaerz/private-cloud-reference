#!/usr/bin/env bash
# hostplane-metrics-check.sh: PVE hosts and the Site B host plane in Prometheus (card hostplane-metrics).
#
#   lab/verify/hostplane-metrics-check.sh [--drill]
#
# Coverage: pve-site-a, pve-site-b, pbs-b and audit-sink-b are up with role, site and
# source=platform; PVE status (version, guests, storage, WireGuard handshake ages), pbs-b's
# datastore use and audit-sink-b's per-host upload age arrive.
# Narrow path: each host's wg-metrics has exactly its edge gateway as peer and only the collector
# as AllowedIP; the node exporters listen on their tunnel / host-plane address only; host.fw
# admits 9100 on wg-metrics from the collector only; the gateways' host_metrics counters and
# msp_oob's rule count the scrapes. Negative: a tenant VM, another platform VM and the host
# itself get nothing new through the link (tenant -> host :9100, ca-a -> host :9100, ca-b ->
# pbs-b :9100, host -> collector's receivers all fail).
# --drill: pbs-b's exporter stops, PlatformMetricsMissing pages through ntfy naming pbs-b, it
# starts again (also on interrupt), the alert resolves.
# Writes evidence/hostplane-metrics-<timestamp>.json (local, gitignored). Bash 3.2.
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
out="evidence/hostplane-metrics-$stamp.json"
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
host() { # site-a|site-b, script -> stdout (root on the PVE host, over wg-oob)
  local t; t=$([ "$1" = site-a ] && echo "$SITE_A_SSH" || echo "$SITE_B_SSH")
  local s="sudo -n "; [ "${t%@*}" = root ] && s=""
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$t" "${s}bash -s" <<<"$2" 2>/dev/null
}
hp() { # vm-ip, script -> stdout (root on a host-plane VM, through pve-site-b's admin key)
  host site-b "ssh -i /root/cloud-ref/hostplane/id_ed25519 -o BatchMode=yes -o UserKnownHostsFile=/root/cloud-ref/hostplane/known_hosts ops@$1 'sudo -n bash -s' <<'HP'
$2
HP"
}
pause() { python3 -I -c 'import sys, time; time.sleep(float(sys.argv[1]))' "$1"; }
pq() { # PromQL on obs-core-b -> "labels value" lines
  on obs-core-b "curl -fsG http://127.0.0.1:9090/api/v1/query --data-urlencode 'query=$1' | python3 -c 'import json,sys; [print(\",\".join(\"%s=%s\" % kv for kv in sorted(r[\"metric\"].items())), r[\"value\"][1]) for r in json.load(sys.stdin)[\"data\"][\"result\"]]'"
}

echo "==> Coverage"
for t in pve-site-a:pve_host:a pve-site-b:pve_host:b pbs-b:pbs:b audit-sink-b:audit_sink:b; do
  n=${t%%:*}; r=${t#*:}; r=${r%%:*}; s=${t##*:}
  record "prom.$n.up" "role=$r,site=$s,source=platform 1" "$(pq "max by (role, site, source) (up{instance=\"$n\"})")"
done
for h in pve-site-a pve-site-b; do
  # The query goes into a variable: bash 3.2 brace-expands "{a, b}" in a "$(... \"...\" ...)"
  # argument (F-71).
  q="count by (__name__) ({instance=\"$h\", __name__=~\"cloud_ref_pve_info|cloud_ref_pve_guests|cloud_ref_pve_storage_bytes|cloud_ref_wg_handshake_age_seconds\"})"
  record "prom.$h.pve_status" "guests info storage wg" "$(pq "$q" | sed -E 's/^__name__=cloud_ref_(pve_)?([a-z]+).*/\2/' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
  # A label-less result is " value": the value is the last field.
  # The query goes into a variable: bash 3.2 brace-expands "{a, b}" in a "$(... \"...\" ...)"
  # argument (F-71).
  q="max(cloud_ref_wg_handshake_age_seconds{instance=\"$h\", iface=\"wg-metrics\"})"
  record "prom.$h.wg_metrics_handshake_fresh" yes "$(pq "$q" | awk '{print ($NF >= 0 && $NF < 180) ? "yes" : "no (" $NF " s)"}')"
done
record "prom.pbs-b.datastore" "total used" "$(pq 'cloud_ref_pbs_datastore_bytes{instance="pbs-b"}' | sed -n 's/.*kind=\([a-z]*\),.*/\1/p' | sort | tr '\n' ' ' | sed 's/ $//')"
record "prom.audit-sink-b.both_hosts_uploading" yes "$(pq 'cloud_ref_audit_last_write_age_seconds' | awk '$2 < 600 {n++} END {print (n >= 2) ? "yes" : "no (" n+0 ")"}')"
record "prom.no_host_unit_down" "" "$(pq 'cloud_ref_unit_active{instance=~"pve-site-a|pve-site-b|pbs-b|audit-sink-b"} == 0')"

echo "==> Narrow path"
for s in site-a site-b; do
  a=$([ $s = site-a ] && echo 10.90.254.21 || echo 10.90.254.22); c=$([ $s = site-a ] && echo 10.90.101.10 || echo 10.90.201.10)
  g=$([ $s = site-a ] && echo edge-gw-a || echo edge-gw-b)
  record "$s.wg_metrics_one_peer_collector_only" "1 $c/32" "$(host $s 'echo $(wg show wg-metrics peers | wc -l) $(wg show wg-metrics allowed-ips | cut -f2)')"
  record "$s.wg_metrics_peer_is_gateway" yes "$(host $s 'wg show wg-metrics peers' | grep -qxF "$(cat lab/workstation/keys/$g.wg0.pub)" && echo yes || echo no)"
  record "$s.exporter_listens_on_tunnel_only" "$a:9100" "$(host $s "ss -Hltn 'sport = :9100' | awk '{print \$4}' | sort -u | tr '\n' ' ' | sed 's/ \$//'")"
  record "$s.host_fw_rule" 1 "$(host $s "grep -c -- '-i wg-metrics -source $c -p tcp -dport 9100' /etc/pve/nodes/\$(hostname -s)/host.fw")"
  record "$s.host_cannot_reach_collector_receivers" yes "$(host $s "timeout 5 bash -c '</dev/tcp/$c/$([ $s = site-a ] && echo 43190 || echo 43290)' 2>/dev/null && echo no || echo yes")"
done
for ip in 10.90.252.20 10.90.252.21; do
  record "hostplane.$ip.exporter_listens_on_own_address" "$ip:9100" "$(hp $ip "ss -Hltn 'sport = :9100' | awk '{print \$4}' | sort -u | tr '\n' ' ' | sed 's/ \$//'")"
  record "hostplane.$ip.guest_fw_9100_obs_core_only" 1 "$(host site-b "grep -c -- '-source 10.90.201.10 -p tcp -dport 9100' /etc/pve/firewall/$([ $ip = 10.90.252.20 ] && echo 8220 || echo 8221).fw")"
done
record "tenant_cannot_reach_host_exporter" yes "$(on tenant-a-app-01 "timeout 5 bash -c '</dev/tcp/10.90.254.21/9100' 2>/dev/null && echo no || echo yes")"
record "ca-a_cannot_reach_host_exporter" yes "$(on ca-a "timeout 5 bash -c '</dev/tcp/10.90.254.21/9100' 2>/dev/null && echo no || echo yes")"
record "ca-b_cannot_reach_pbs-b_exporter" yes "$(on ca-b "timeout 5 bash -c '</dev/tcp/10.90.252.20/9100' 2>/dev/null && echo no || echo yes")"
record "ca-b_cannot_reach_pbs-b_api" yes "$(on ca-b "timeout 5 bash -c '</dev/tcp/10.90.252.20/8007' 2>/dev/null && echo no || echo yes")"
# The counted rule sees only new connections (it follows the established-accept) and the
# collectors keep theirs open: open one fresh connection per site before reading the counters.
on alloy-gw-a "curl -s -o /dev/null -m 5 http://10.90.254.21:9100/metrics" >/dev/null
on obs-core-b "curl -s -o /dev/null -m 5 http://10.90.254.22:9100/metrics" >/dev/null
for g in edge-gw-a edge-gw-b; do
  record "$g.host_metrics_counter_counts" yes "$(on $g "nft list counter inet msp-edge host_metrics | awk '/packets/ {print (\$2 > 0) ? \"yes\" : \"no\"}'")"
done
record "site-b.msp_oob_rule_counts" yes "$(host site-b "nft list chain inet msp_oob forward | awk '/wg-metrics. ip saddr/ {for (i = 1; i <= NF; i++) if (\$i == \"packets\") print (\$(i+1) > 0) ? \"yes\" : \"no\"}'")"

if [ "${1:-}" = --drill ]; then
  echo "==> Drill: pbs-b's exporter stops"
  t0=$(date +%s)
  hp 10.90.252.20 'systemctl stop prometheus-node-exporter' >/dev/null
  trap 'hp 10.90.252.20 "systemctl start prometheus-node-exporter" >/dev/null' EXIT INT TERM
  echo "    waiting for the page (up = 0, then 1 min pending)"
  i=0; m=""
  while [ $i -lt 40 ]; do
    m=$("$here/ntfy-poll.sh" "$t0" | python3 -I -c '
import json, sys
for l in sys.stdin:
    try: m = json.loads(l)
    except ValueError: continue
    if m.get("title") == "FIRING: PlatformMetricsMissing" and "#pbs-b" in m.get("message", ""):
        print(m["time"]); break')
    [ -n "$m" ] && break
    [ $((i % 3)) -eq 2 ] && echo "    ... $(( $(date +%s) - t0 )) s, no page yet"
    pause 10; i=$((i + 1))
  done
  note "PlatformMetricsMissing for pbs-b paged $([ -n "$m" ] && echo "$((m - t0)) s" || echo never) after its exporter stopped"
  record "drill.pbs-b_missing_paged_under_4min" yes "$([ -n "$m" ] && [ $((m - t0)) -lt 240 ] && echo yes || echo no)"
  hp 10.90.252.20 'systemctl start prometheus-node-exporter' >/dev/null
  trap - EXIT INT TERM
  echo "    waiting for the alert to resolve"
  i=0; st=""
  while [ $i -lt 30 ]; do st=$(pq 'ALERTS{alertname="PlatformMetricsMissing", alertstate="firing"}'); [ -z "$st" ] && break; pause 10; i=$((i + 1)); done
  record "drill.alert_resolves" "" "$st"
fi

printf '{"test":"hostplane-metrics","timestamp":"%s","notes":"%s","checks":[%s],"pass":%s}\n' "$ts" "$(json_escape "${notes# }")" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
