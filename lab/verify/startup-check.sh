#!/usr/bin/env bash
# startup-check.sh: startup ordering drill (card startup-delays, section 6, F-23).
#
#   lab/verify/startup-check.sh site-a
#
# Config: every kit VM with a tier-<name> tag starts on boot with the stage's startup
# order/up/down; the probe never starts on boot; OpenTofu shows no drift (it ignores startup).
# Drill: PVE's own boot and shutdown paths on the kit VMs only (pvenode stopall/startall
# --vms, the same code that runs at host shutdown and boot; non-kit guests are not touched
# and their uptime is compared before/after):
#   - shutdown runs in reverse tier order (tenant before edge)
#   - start runs in tier order, the tenant only after the edge tier's up delay
#   - the edge gateway is ready (forward gate, ip_forward=1, DNS on the tenant VLAN, wg0)
#     before the tenant starts: the up delay covers the real ready time (margin recorded)
#   - after the start the tenant has DNS and NTP from the gateway without intervention
# Writes evidence/startup-<site>-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
case "${1:-}" in
  site-a) gw="edge-gw-a"; gw_wg0=10.90.254.1; tenant="tenant-a-app-01"; vlan=110
          edge_vmid=8101; tenant_vmid=8121; probe_vmid=8150 ;;
  *) echo "usage: $0 site-a" >&2; exit 2 ;;
esac
site=$1
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
cd "$repo" || exit 1
kit="$edge_vmid,$tenant_vmid"

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/startup-$site-$stamp.json"
tmpd=$(mktemp -d)
trap 'rm -rf "$tmpd"' EXIT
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
hsh() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$SITE_A_SSH" "sudo -n bash -s"; }
gwsh() { ssh -o BatchMode=yes -o ConnectTimeout=5 -b 10.90.254.10 "ops@$gw_wg0" "sudo -n bash -s"; }
on() { # host script (as root via the inventory)
  ansible "$1" -b -m ansible.builtin.shell -a "$2" -o 2>/dev/null \
    | sed -n 's/^[^|]* | [A-Z]* | rc=[0-9]* | (stdout) //p' | sed 's/\\n/\n/g'
}
ge() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 >= b+0)}'; }
gt() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 > b+0)}'; }

echo "==> startup check for $site"

# --- config -------------------------------------------------------------------------
c=$(hsh <<EOF
for v in $edge_vmid $tenant_vmid $probe_vmid; do
  echo "onboot_\$v=\$(qm config \$v | sed -n 's/^onboot: //p')"
  echo "startup_\$v=\$(qm config \$v | sed -n 's/^startup: //p')"
done
EOF
)
record config.edge.onboot 1 "$(val "$c" "onboot_$edge_vmid")"
record config.edge.startup "order=10,up=45,down=60" "$(val "$c" "startup_$edge_vmid")"
record config.tenant.onboot 1 "$(val "$c" "onboot_$tenant_vmid")"
record config.tenant.startup "order=40,up=0,down=60" "$(val "$c" "startup_$tenant_vmid")"
record config.probe.never_on_boot "0" "$(val "$c" "onboot_$probe_vmid")"
tofu/run.sh plan -detailed-exitcode -input=false -no-color -var power_on=true >/dev/null 2>&1
record config.tofu_no_drift 0 "$?"
up_delay=$(val "$c" "startup_$edge_vmid" | sed -n 's/.*up=\([0-9]*\).*/\1/p')

# Non-kit guests running now, with their uptime (they must keep running through the drill).
others0=$(echo "qm list | awk 'NR>1 && \$3==\"running\" && (\$1<8100 || \$1>8299) {print \$1}' | while read -r v; do echo \"\$v \$(qm status \$v --verbose | sed -n 's/^uptime: //p')\"; done" | hsh)

# --- drill ---------------------------------------------------------------------------
# Host-side poller: epoch timestamps of each kit VM's state changes.
watch_vms() { # seconds outfile
  hsh > "$2" 2>&1 <<EOF &
end=\$((\$(date +%s) + $1)); prev=""
while [ \$(date +%s) -lt \$end ]; do
  now=""; for v in $edge_vmid $tenant_vmid; do now="\$now \$v:\$(qm status \$v | awk '{print \$2}')"; done
  [ "\$now" != "\$prev" ] && echo "\$(date +%s.%N)\$now"; prev=\$now
  sleep 0.5
done
EOF
  watch_pid=$!
}
first_time() { # file vmid state -> epoch of the first line where vmid has state
  awk -v k="$2:$3" '{for (i = 2; i <= NF; i++) if ($i == k) {print $1; exit}}' "$1"
}

echo "    shutdown (pvenode stopall --vms $kit) ..."
watch_vms 200 "$tmpd/stop"
echo "pvenode stopall --vms $kit --timeout 90 >/dev/null 2>&1; echo rc=\$?" | hsh > "$tmpd/stoprc"
sleep 2; kill "$watch_pid" 2>/dev/null; wait "$watch_pid" 2>/dev/null
record drill.stopall_rc 0 "$(val "$(cat "$tmpd/stoprc")" rc)"
te=$(first_time "$tmpd/stop" "$edge_vmid" stopped); tt=$(first_time "$tmpd/stop" "$tenant_vmid" stopped)
record drill.shutdown.both_stopped yes "$([ -n "$te" ] && [ -n "$tt" ] && echo yes || echo no)"
echo "        tenant stopped $(awk -v a="$tt" -v b="$te" 'BEGIN{printf "%.1f", b-a}') s before the edge"
# Sequential, not concurrent: PVE's task log shows the edge's shutdown task starting only
# after the tenant's had ended.
tk=$(echo "pvesh get /nodes/\$(hostname -s)/tasks --typefilter qmshutdown --limit 10 --output-format json" | hsh | python3 -I -c '
import json, sys
seen = {}
for t in json.load(sys.stdin):
    seen.setdefault(t["id"], t)
e, t = seen.get(sys.argv[1]), seen.get(sys.argv[2])
print("yes" if e and t and t.get("endtime") and e["starttime"] >= t["endtime"] else "no")' "$edge_vmid" "$tenant_vmid")
record drill.shutdown.edge_task_after_tenant_task yes "$tk"
record drill.shutdown.reverse_order_tenant_first yes "$([ -n "$te" ] && [ -n "$tt" ] && gt "$te" "$tt" && echo yes || echo no)"

echo "    start (pvenode startall --vms $kit) ..."
watch_vms 240 "$tmpd/start"
# Readiness of the edge gateway, polled from the workstation over wg0.
(
  end=$(( $(date +%s) + 180 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    r=$(echo "[ \"\$(systemctl is-active cloud-ref-forward-gate)\" = active ] && [ \"\$(sysctl -n net.ipv4.ip_forward)\" = 1 ] && ss -Hlnu 'src 10.90.$vlan.1 and sport = :53' | grep -q . && echo ready" | gwsh 2>/dev/null)
    [ "$r" = ready ] && { python3 -c 'import time; print("%.3f" % time.time())'; exit 0; }
    sleep 1
  done
  echo none
) > "$tmpd/ready" &
ready_pid=$!
echo "pvenode startall --vms $kit >/dev/null 2>&1; echo rc=\$?" | hsh > "$tmpd/startrc"
wait "$ready_pid"
i=0; up=no
while [ $i -lt 36 ]; do [ "$(on "$tenant" 'echo up=yes' | sed -n 's/^up=//p')" = yes ] && { up=yes; break; }; sleep 5; i=$((i + 1)); done
kill "$watch_pid" 2>/dev/null; wait "$watch_pid" 2>/dev/null
record drill.startall_rc 0 "$(val "$(cat "$tmpd/startrc")" rc)"
se=$(first_time "$tmpd/start" "$edge_vmid" running); st=$(first_time "$tmpd/start" "$tenant_vmid" running)
rd=$(cat "$tmpd/ready")
gap=$(awk -v a="$se" -v b="$st" 'BEGIN{printf "%.1f", b-a}')
ready_after=$(awk -v a="$se" -v b="$rd" 'BEGIN{printf "%.1f", b-a}')
margin=$(awk -v a="$rd" -v b="$st" 'BEGIN{printf "%.1f", b-a}')
echo "        edge running -> edge ready: ${ready_after} s; edge running -> tenant running: ${gap} s; margin: ${margin} s"
record drill.start.edge_first yes "$([ -n "$se" ] && [ -n "$st" ] && gt "$st" "$se" && echo yes || echo no)"
record drill.start.tenant_after_up_delay yes "$(ge "$gap" "$((up_delay - 2))" && echo yes || echo "no (${gap} s)")"
record drill.start.edge_ready_before_tenant yes "$([ "$rd" != none ] && ge "$margin" 0 && echo yes || echo "no (ready ${ready_after} s, margin ${margin} s)")"
record drill.start.tenant_reachable_via_gateway yes "$up"

# The tenant has DNS and NTP from the gateway without intervention.
t=$(on "$tenant" "echo dns=\$(python3 -c '
import socket, struct
q = struct.pack(\"!HHHHHH\", 0x5747, 0x0100, 1, 0, 0, 0)
for l in \"$gw.msp.internal\".split(\".\"): q += bytes([len(l)]) + l.encode()
q += b\"\\x00\\x00\\x01\\x00\\x01\"
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3)
s.sendto(q, (\"10.90.$vlan.1\", 53))
try: r = s.recv(512); print(socket.inet_ntoa(r[-4:]))
except socket.timeout: print(\"timeout\")')
echo ntp=\$(timeout 20 chronyd -Q -t 15 'server 10.90.$vlan.1 iburst maxsamples 1' 2>&1 | grep -q 'System clock wrong by' && echo answers || echo silent)")
record after.tenant_dns_on_gateway "10.90.$vlan.1" "$(val "$t" dns)"
record after.tenant_ntp_on_gateway answers "$(val "$t" ntp)"

# Non-kit guests: still running, not restarted.
others1=$(echo "qm list | awk 'NR>1 && \$3==\"running\" && (\$1<8100 || \$1>8299) {print \$1}' | while read -r v; do echo \"\$v \$(qm status \$v --verbose | sed -n 's/^uptime: //p')\"; done" | hsh)
restarted=$(printf '%s\n' "$others0" | while read -r v u; do
  [ -n "$v" ] || continue
  u1=$(printf '%s\n' "$others1" | awk -v v="$v" '$1==v{print $2}')
  { [ -z "$u1" ] || [ "$u1" -lt "$u" ]; } && echo "$v"
done | tr '\n' ' ')
record after.non_kit_guests_untouched "" "${restarted% }"

printf '{"test":"startup","site":"%s","timestamp":"%s","edge_ready_s":"%s","tenant_gap_s":"%s","margin_s":"%s","checks":[%s],"pass":%s}\n' \
  "$site" "$ts" "$ready_after" "$gap" "$margin" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
