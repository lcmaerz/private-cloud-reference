#!/usr/bin/env bash
# metrics-check.sh: metrics pipeline, Grafana and dead-man heartbeats (card obs-metrics).
#
#   lab/verify/metrics-check.sh
#
# obs-core-b: Prometheus, Grafana, Alertmanager and the forwarder on loopback only; Nginx lets
# only the metrics write certificate (issued by ca-a) remote-write, no reads. Prometheus holds
# alloy-gw-a's and both tenant VMs' series with the gateway's labels (tenant_id/data_class from
# the port). Dead-man: pinned egress (hypervisor rules = vars/deadman.yml, nothing else out),
# ping URL files root-only, heartbeats succeed, the monitor's three checks are up. Grafana: no
# anonymous access, no sign-up, operator login from the Keychain works (through the tunnel).
# Writes evidence/metrics-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/metrics-$stamp.json"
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
pq() { # PromQL instant query on obs-core-b -> one line per series: labels value
  on obs-core-b "curl -fsG http://127.0.0.1:9090/api/v1/query --data-urlencode 'query=$1' | python3 -c 'import json,sys; [print(\",\".join(\"%s=%s\" % kv for kv in sorted(r[\"metric\"].items())), r[\"value\"][1]) for r in json.load(sys.stdin)[\"data\"][\"result\"]]'"
}

echo "==> obs-core-b: listeners and the write path"
record "obs.only_nginx_and_platform_receiver_on_network" "10.90.201.10:43290 10.90.201.10:443" "$(on obs-core-b "ss -Hltn | awk '{print \$4}' | grep -v -E '^(127\\.0\\.0\\.1|\\[::1\\]):' | grep -v -E '^(0\\.0\\.0\\.0|\\*|\\[::\\]):22\$' | sort -u | tr '\n' ' ' | sed 's/ \$//'")"
for p in 9090 3000 9093 9098 9099; do
  record "obs.port_${p}_loopback_only" "127.0.0.1:$p" "$(on obs-core-b "ss -Hltn 'sport = :$p' | awk '{print \$4}' | sort -u | tr '\n' ' ' | sed 's/ \$//'")"
done
# From alloy-gw-a (the only client allowed by the hypervisor firewall), different certificates.
w() { # cert method path -> HTTP status at obs-core-b's Nginx
  on alloy-gw-a "c=/etc/cloud-ref/tls; curl -s -o /dev/null -w '%{http_code}' --cacert /etc/pki/ca-trust/source/anchors/cloud-ref-root.crt ${1:+--cert \$c/$1.crt --key \$c/$1.key} -X $2 -H 'Content-Type: application/x-protobuf' -H 'Content-Encoding: snappy' --data-binary '' --resolve obs-core-b.msp.internal:443:10.90.201.10 https://obs-core-b.msp.internal$3"
}
code=$(w metrics POST /api/v1/write)
record "proxy.metrics_cert_reaches_prometheus" yes "$([ "$code" != 403 ] && [ "$code" != 000 ] && echo yes || echo "no ($code)")"
record "proxy.metrics_cert_query_denied" 403 "$(w metrics GET '/api/v1/query?query=up')"
record "proxy.metrics_cert_loki_push_denied" 403 "$(w metrics POST /loki/api/v1/push)"
record "proxy.sec_cert_remote_write_denied" 403 "$(w sec-tenant-a POST /api/v1/write)"
record "proxy.app_cert_remote_write_denied" 403 "$(w app-tenant-b POST /api/v1/write)"
record "proxy.host_cert_remote_write_denied" 403 "$(w host POST /api/v1/write)"
record "proxy.no_cert_refused" 400 "$(w '' POST /api/v1/write)"

echo "==> Prometheus: series and labels"
up=$(pq 'up{site="a"}')
for inst in alloy-gw-a tenant-a-app-01.msp.internal tenant-b-app-01.msp.internal; do
  record "prom.up_${inst%%.*}" yes "$(echo "$up" | grep "instance=$inst," | grep -q ' 1$' && echo yes || echo no)"
done
record "prom.tenant_a_labels" "data_class=c3,tenant_id=a" "$(pq 'count by (tenant_id, data_class) (node_memory_MemAvailable_bytes{instance="tenant-a-app-01.msp.internal"})' | sed 's/ .*//')"
record "prom.tenant_b_labels" "data_class=c2,tenant_id=b" "$(pq 'count by (tenant_id, data_class) (node_memory_MemAvailable_bytes{instance="tenant-b-app-01.msp.internal"})' | sed 's/ .*//')"
record "prom.no_platform_series_with_tenant" "" "$(pq 'count by (instance) ({role="alloy_gw", tenant_id!=""})')"
age=$(pq 'time() - max(timestamp(up{site="a", role="alloy_gw"}))' | awk '{printf "%d", $2}')
record "prom.site_a_delivery_fresh" yes "$([ "${age:-9999}" -le 45 ] && echo yes || echo "no (${age} s)")"
record "prom.ooo_window_2h" yes "$(on obs-core-b "curl -fs http://127.0.0.1:9090/api/v1/status/config | grep -q 'out_of_order_time_window: 2h' && echo yes || echo no")"
record "prom.watchdog_firing" 1 "$(pq 'ALERTS{alertname="Watchdog", alertstate="firing"}' | awk '{print $2}')"
record "gw.production_queue" "45000 2 2" "$(on alloy-gw-a "awk '/queue_config/ {q=1} q && /capacity|min_shards|max_shards/ {printf \"%s \", \$3} q && /}/ {q=0}' /etc/alloy/config.alloy | sed 's/ \$//'")"

echo "==> Dead-man: egress pinned, secrets root-only, heartbeats"
want=$(python3 -I -c 'import re,sys; print(",".join(re.search(r"deadman_ips: \[(.*)\]", open(sys.argv[1]).read()).group(1).replace(" ", "").split(",")))' playbooks/vars/deadman.yml)
record "pin.tofu_matches_vars" "$want" "$(sed -n 's/^ *deadman_ips *= *"\(.*\)"/\1/p' tofu/obs.tf)"
for h in alloy-gw-a obs-core-b; do
  first=${want%%,*}
  record "$h.reaches_monitor" yes "$(on $h "curl -s -o /dev/null -m 10 --resolve hc-ping.com:443:$first -w '%{http_code}' https://hc-ping.com/ | grep -q '^[23]' && echo yes || echo no")"
  record "$h.no_other_internet" no "$(on $h "curl -s -o /dev/null -m 6 https://1.1.1.1/ && echo yes || echo no")"
  record "$h.ping_urls_root_0600" yes "$(on $h "s=\$(stat -c '%U %a' /etc/cloud-ref/deadman/*.url | sort -u); [ \"\$s\" = 'root 600' ] && [ \"\$(stat -c '%a' /etc/cloud-ref/deadman)\" = 700 ] && echo yes || echo \"no (\$s)\"")"
done
record "alloy-gw-a.url_files" "site-a-alive.url site-a-to-b.url" "$(on alloy-gw-a "ls /etc/cloud-ref/deadman | tr '\n' ' ' | sed 's/ \$//'")"
record "obs-core-b.url_files" "paging.url site-b-alive.url" "$(on obs-core-b "ls /etc/cloud-ref/deadman | tr '\n' ' ' | sed 's/ \$//'")"
record "alloy-gw-a.heartbeat_ok" yes "$(on alloy-gw-a "systemctl is-active -q cloud-ref-deadman.timer && [ \$(journalctl -q -t cloud-ref-deadman --since -2min -p warning | wc -l) = 0 ] && [ \$(systemctl show cloud-ref-deadman.service -p ExecMainStatus --value) = 0 ] && echo yes || echo no")"
record "obs-core-b.forwarder_pings_ok" yes "$(on obs-core-b "j=\$(journalctl -q -t cloud-ref-deadman --since -2min -o cat); echo \"\$j\" | grep -q 'ping site-b-alive ok' && ! echo \"\$j\" | grep -q FAILED && echo yes || echo no")"
for e in edge-gw-a:deadman_a edge-gw-b:deadman_b; do
  h=${e%%:*}; c=${e##*:}
  record "$h.counter_${c}_counting" yes "$(on $h "nft list counter inet msp-edge $c | awk '/packets/ {print (\$2 > 0) ? \"yes\" : \"no\"}'")"
done
st=$(security find-generic-password -s cloud-ref-deadman -a api-readonly -w 2>/dev/null | python3 -I -c '
import json, sys, urllib.request
k = sys.stdin.read().strip()
r = urllib.request.urlopen(urllib.request.Request("https://healthchecks.io/api/v3/checks/", headers={"X-Api-Key": k}), timeout=15)
print(" ".join("%s=%s" % (c["name"].replace("cloud-ref-", ""), c["status"]) for c in sorted(json.load(r)["checks"], key=lambda c: c["name"]) if c["name"] != "cloud-ref-evidence"))' 2>/dev/null)
record "monitor.all_up" "paging=up site-a-alive=up site-a-to-b=up site-b-alive=up" "$st"

echo "==> Grafana (through the operator tunnel)"
lab/workstation/grafana.sh --password >/dev/null 2>&1; pbcopy </dev/null
GRAFANA_LOCAL_PORT=13000 lab/workstation/grafana.sh >/dev/null 2>&1 &
tp=$!
i=0; while [ $i -lt 20 ] && ! curl -s -o /dev/null http://127.0.0.1:13000/api/health; do python3 -c 'import time; time.sleep(1)'; i=$((i + 1)); done
g() { security find-generic-password -s cloud-ref-grafana -a admin -w | python3 -I -c 'import sys; print("user = \"admin:%s\"" % sys.stdin.read().strip())' | curl -s -K - "$@"; }
record "grafana.anonymous_denied" 401 "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:13000/api/search)"
record "grafana.signup_denied" yes "$(code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '{"email":"x@example.invalid","password":"x"}' http://127.0.0.1:13000/api/user/signup); [ "$code" = 401 ] || [ "$code" = 403 ] || [ "$code" = 404 ] && echo yes || echo "no ($code)")"
record "grafana.operator_login" admin "$(g http://127.0.0.1:13000/api/user | python3 -c 'import json,sys; print(json.load(sys.stdin).get("login"))' 2>/dev/null)"
record "grafana.datasources" "Loki app-tenant-a,Loki app-tenant-b,Loki security-tenant-a,Loki security-tenant-b,Prometheus" "$(g http://127.0.0.1:13000/api/datasources | python3 -c 'import json,sys; print(",".join(sorted(d["name"] for d in json.load(sys.stdin))))' 2>/dev/null)"
record "grafana.prometheus_query" success "$(g 'http://127.0.0.1:13000/api/datasources/proxy/uid/cr-prometheus/api/v1/query?query=up' | python3 -c 'import json,sys; print(json.load(sys.stdin)["status"])' 2>/dev/null)"
record "grafana.loki_per_orgid" OK "$(g http://127.0.0.1:13000/api/datasources/uid/cr-loki-security-tenant-b/health | python3 -c 'import json,sys; print(json.load(sys.stdin)["status"])' 2>/dev/null)"
record "grafana.dashboard" "cloud-ref overview" "$(g 'http://127.0.0.1:13000/api/search?type=dash-db&query=cloud-ref' | python3 -c 'import json,sys; print(",".join(d["title"] for d in json.load(sys.stdin)))' 2>/dev/null)"
kill $tp 2>/dev/null; wait $tp 2>/dev/null

printf '{"test":"metrics","timestamp":"%s","checks":[%s],"pass":%s}\n' "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
