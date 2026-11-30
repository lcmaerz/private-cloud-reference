#!/usr/bin/env bash
# coverage-check.sh: metrics from every kit host (card metrics-coverage).
#
#   lab/verify/coverage-check.sh [--drill]
#
# Every kit host but the powered-off probe delivers metrics to Prometheus: platform hosts with
# site, role and source=platform from their own site's collector (Site A: alloy-gw-a :43190,
# Site B: obs-core-b :43290), never with tenant labels; the scrape rate is complete (no silent
# loss); the edge gateways export their msp-edge counters and forward-gate state, and they
# match nft on the gateway; agents listen on loopback only and run with the limits; hosts
# outside the mirror carry only the mirror's grafana repo (Alloy only) beside their base repos;
# the receivers refuse a client without a certificate and are closed to tenant VLANs.
# --drill: stops Alloy on ca-b, PlatformMetricsMissing pages through ntfy naming ca-b in the
# runbook URL, Alloy restarts, the alert resolves.
# Writes evidence/coverage-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo"
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/coverage-$stamp.json"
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
pq() { # PromQL instant query on obs-core-b -> "labels value" lines
  on obs-core-b "curl -fsG http://127.0.0.1:9090/api/v1/query --data-urlencode 'query=$1' | python3 -c 'import json,sys; [print(\",\".join(\"%s=%s\" % kv for kv in sorted(r[\"metric\"].items())), r[\"value\"][1]) for r in json.load(sys.stdin)[\"data\"][\"result\"]]'"
}

platform="edge-gw-a ca-a repo-sync-a repo-serve-a edge-gw-b ca-b obs-core-b"
site_of() { case "$1" in *-a) echo a ;; *) echo b ;; esac; }
role_of() { case "$1" in edge-gw-*) echo edge_gw ;; ca-*) echo ca ;; repo-sync-*) echo repo_sync ;; repo-serve-*) echo repo_serve ;; obs-core-*) echo obs_core ;; esac; }

echo "==> Every kit host delivers"
for h in $platform; do
  record "prom.$h.labels" "role=$(role_of "$h"),site=$(site_of "$h"),source=platform" "$(pq "count by (role, site, source) (up{instance=\"$h\"})" | sed 's/ .*//')"
  # Complete rate: node_load1 every 30 s (15 s on obs-core-b) over 5 minutes, ending 1 minute
  # ago (OTLP batching delays the newest samples).
  n=$(pq "count_over_time(node_load1{instance=\"$h\"}[5m] offset 1m)" | awk '{print $2}')
  want=$([ "$h" = obs-core-b ] && echo 18 || echo 9)
  record "prom.$h.no_sample_loss" yes "$([ "${n:-0}" -ge "$want" ] && echo yes || echo "no (${n:-0} of ~$((want + 1)) in 5 min)")"
done
for h in alloy-gw-a tenant-a-app-01 tenant-b-app-01; do
  record "prom.$h.up" yes "$(pq "max(up{instance=~\"$h(\\\\.msp\\\\.internal)?\"})" | grep -q ' 1$' && echo yes || echo no)"
done
record "prom.no_tenant_labels_on_platform" "" "$(pq 'count({source="platform", tenant_id!=""}) or count({source="platform", data_class!=""})')"
record "prom.no_metrics_missing_alert" "" "$(pq 'ALERTS{alertname="PlatformMetricsMissing", alertstate="firing"}')"

echo "==> Edge gateways: counters and gate"
for g in edge-gw-a edge-gw-b; do
  record "$g.ip_forward_metric" 1 "$(pq "cloud_ref_edge_ip_forward{instance=\"$g\"}" | awk '{print $2}')"
  record "$g.table_present_metric" 1 "$(pq "cloud_ref_edge_table_present{instance=\"$g\"}" | awk '{print $2}')"
  names=$(on "$g" "nft -j list counters table inet msp-edge | python3 -c 'import json,sys; print(\" \".join(sorted(o[\"counter\"][\"name\"] for o in json.load(sys.stdin)[\"nftables\"] if \"counter\" in o)))'")
  got=$(pq "cloud_ref_nft_counter_packets_total{instance=\"$g\"}" | sed -n 's/.*,name=\([^,]*\),.*/\1/p' | sort | tr '\n' ' ' | sed 's/ $//')
  record "$g.every_named_counter_exported" "$names" "$got"
done

echo "==> Agents: loopback only, limits, repositories"
for h in $platform; do
  [ "$h" = obs-core-b ] && continue
  record "$h.agent_loopback_only" "127.0.0.1:12345" "$(on "$h" "ss -Hltnp | grep '\"alloy\"' | awk '{print \$4}' | sort -u | tr '\n' ' ' | sed 's/ \$//'")"
  record "$h.agent_limits" "201326592 150ms" "$(on "$h" "echo \$(systemctl show alloy -p MemoryMax --value) \$(systemctl show alloy -p CPUQuotaPerSecUSec --value)")"
done
for h in edge-gw-a repo-sync-a edge-gw-b ca-b; do
  record "$h.grafana_repo_alloy_only" "includepkgs=alloy" "$(on "$h" "grep -h '^includepkgs' /etc/yum.repos.d/cloud-ref-grafana.repo")"
  record "$h.base_repos_untouched" yes "$(on "$h" "dnf -q repolist 2>/dev/null | awk 'NR>1 {print \$1}' | grep -qx baseos && echo yes || echo no")"
done
# Counters restart with every ruleset load: make the flows happen first (signed metadata refresh).
for h in ca-b edge-gw-b; do
  record "$h.grafana_repo_reachable_over_wg0" yes "$(on "$h" "dnf -y -q --disablerepo='*' --enablerepo=cloud-ref-grafana --refresh makecache >/dev/null 2>&1 && echo yes || echo no")"
done
for c in edge-gw-a:cab_to_repo edge-gw-a:edgeb_to_repo edge-gw-b:cab_to_repo; do
  record "${c%%:*}.counter_${c##*:}_counted" yes "$(on "${c%%:*}" "nft list counter inet msp-edge ${c##*:} | awk '/packets/ {print (\$2 > 0) ? \"yes\" : \"no\"}'")"
done

echo "==> Receivers"
record "alloy-gw-a.platform_receiver_needs_cert" yes "$(on ca-a "curl -s -o /dev/null -m 5 --cacert /etc/pki/ca-trust/source/anchors/cloud-ref-root.crt --resolve alloy-gw-a.msp.internal:43190:10.90.101.10 https://alloy-gw-a.msp.internal:43190/ ; [ \$? -ne 0 ] && echo yes || echo no")"
record "obs-core-b.platform_receiver_needs_cert" yes "$(on ca-b "curl -s -o /dev/null -m 5 --cacert /etc/pki/ca-trust/source/anchors/cloud-ref-root.crt --resolve obs-core-b.msp.internal:43290:10.90.201.10 https://obs-core-b.msp.internal:43290/ ; [ \$? -ne 0 ] && echo yes || echo no")"
record "tenant_vlan_cannot_reach_43190" yes "$(on tenant-a-app-01 "timeout 5 bash -c '</dev/tcp/10.90.101.10/43190' 2>/dev/null && echo no || echo yes")"
record "obs-core-b.listeners" "10.90.201.10:43290 10.90.201.10:443" "$(on obs-core-b "ss -Hltn | awk '{print \$4}' | grep -v -E '^(127\\.0\\.0\\.1|\\[::1\\]):' | grep -v -E '^(0\\.0\\.0\\.0|\\*|\\[::\\]):22\$' | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ \$//'")"

if [ "${1:-}" = --drill ]; then
  echo "==> Drill: ca-b's agent stops"
  t0=$(date +%s)
  on ca-b "systemctl stop alloy" >/dev/null
  # Whatever happens, ca-b's agent comes back (an interrupted drill must not leave it stopped).
  trap 'on ca-b "systemctl start alloy" >/dev/null' EXIT INT TERM
  echo "    waiting for the page (alert after ~3-4 min: no sample for 3 min, then 1 min pending)"
  i=0; m=""
  while [ $i -lt 60 ]; do
    m=$(security find-generic-password -s cloud-ref-ntfy -a topic -w 2>/dev/null \
      | python3 -I -c 'import sys; print("url = \"https://ntfy.sh/%s/json?poll=1&since=%s\"" % (sys.stdin.read().strip(), sys.argv[1]))' "$t0" \
      | curl -fsS -m 20 -K - 2>/dev/null | python3 -I -c '
import json, sys
for l in sys.stdin:
    try: m = json.loads(l)
    except ValueError: continue
    if m.get("title") == "FIRING: PlatformMetricsMissing" and "#ca-b" in m.get("message", ""):
        print(m["time"]); break')
    [ -n "$m" ] && break
    [ $((i % 3)) -eq 2 ] && echo "    ... $(( $(date +%s) - t0 )) s, no page yet"
    pause 10; i=$((i + 1))
  done
  note "PlatformMetricsMissing for ca-b paged $([ -n "$m" ] && echo "$((m - t0)) s" || echo never) after its agent stopped"
  record "drill.ca-b_missing_paged_under_6min" yes "$([ -n "$m" ] && [ $((m - t0)) -lt 360 ] && echo yes || echo no)"
  on ca-b "systemctl start alloy" >/dev/null
  trap - EXIT INT TERM
  echo "    waiting for the alert to resolve"
  i=0; st=""
  while [ $i -lt 40 ]; do st=$(pq 'ALERTS{alertname="PlatformMetricsMissing", alertstate="firing"}'); [ -z "$st" ] && break; pause 10; i=$((i + 1)); done
  record "drill.alert_resolves" "" "$st"
fi

printf '{"test":"coverage","timestamp":"%s","notes":"%s","checks":[%s],"pass":%s}\n' "$ts" "$(json_escape "${notes# }")" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
