#!/usr/bin/env bash
# hostplane-check.sh: active checks of the Site B host plane (card site-b-hostplane, E-01,
# S-01) including RFC section 8 Test 3 step 7.
#
#   lab/verify/hostplane-check.sh
#
# pve-site-b:  vmbr91 = 10.90.252.1/24, no physical port, IPv6 off; apt-cacher-ng only on
#              10.90.252.1:3142, serves Debian/Proxmox, refuses anything else; chrony serves
#              vmbr91; msp_oob loaded with forwarding on exactly wg-oob/vmbr91
# VMs:         pbs-b / audit-sink-b running, guest firewall on with ipfilter, in their own
#              pool; no OpenTofu token can see them or attach vmbr91 (INV-02)
# from inside: apt through the cache works; direct internet, the host's API and other
#              host-plane ports are blocked; PBS up with datastore cloud-ref; journal-remote up
# Test 3 step 7 (E-01 through both proxmox-firewall and msp_oob):
#              pve-site-a -> pbs-b:8007 and audit-sink-b:19532 pass; pve-site-a -> pbs-b:22
#              and audit-sink-b:8007 are logged "msp_oob drop:" and dropped (counter rises);
#              operator -> pbs-b:8007 passes, operator -> audit-sink-b:19532 and pbs-b:22 don't
# Audit:       both hosts' journals arrive on audit-sink-b (marker line from each); each
#              host's own journal is sealed (FSS, F-34) and verifies with its offline key
# Writes evidence/hostplane-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
cd "$repo" || exit 1
asudo="sudo -n "; [ "${SITE_A_SSH%@*}" = root ] && asudo=""
bsudo="sudo -n "; [ "${SITE_B_SSH%@*}" = root ] && bsudo=""
ash() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$SITE_A_SSH" "${asudo}bash -s"; }
bsh() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$SITE_B_SSH" "${bsudo}bash -s"; }
# Root on a host-plane VM, from pve-site-b with the host-plane admin key.
vsh() { # ip
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$SITE_B_SSH" "${bsudo}ssh -i /root/cloud-ref/hostplane/id_ed25519 -o BatchMode=yes -o ConnectTimeout=8 -o UserKnownHostsFile=/root/cloud-ref/hostplane/known_hosts ops@$1 sudo -n bash -s"
}

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/hostplane-$stamp.json"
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

echo "==> host plane check (Site B)"

# --- pve-site-b ------------------------------------------------------------------------
h=$(bsh <<'EOF'
echo "addr=$(ip -4 -o addr show dev vmbr91 | awk '{print $4}')"
echo "ports=$(ip -o link show master vmbr91 | awk -F': ' '{print $2}' | sed 's/@.*//' | grep -vE '^(tap|fwpr|veth)' | tr '\n' ' ' | sed 's/ $//')"
echo "ipv6_off=$(sysctl -n net.ipv6.conf.vmbr91.disable_ipv6)"
echo "acng_listen=$(ss -Htln 'sport = :3142' | awk '{print $4}' | tr '\n' ' ' | sed 's/ $//')"
p() { curl -s -m 15 -o /dev/null -w '%{http_code}' -x http://10.90.252.1:3142 "$1"; }
echo "acng_debian=$(p http://deb.debian.org/debian/dists/trixie/Release)"
echo "acng_security=$(p http://security.debian.org/debian-security/dists/trixie-security/Release)"
echo "acng_pbs=$(p http://download.proxmox.com/debian/pbs/dists/trixie/Release)"
echo "acng_ubuntu=$(p http://archive.ubuntu.com/ubuntu/dists/noble/Release)"
echo "acng_other=$(p http://example.com/)"
echo "acng_pve=$(p http://download.proxmox.com/debian/pve/dists/trixie/Release)"
echo "chrony_allow=$(grep -c 'allow 10.90.252.0/24' /etc/chrony/conf.d/cloud-ref-hostplane.conf 2>/dev/null)"
echo "msp_oob=$(nft list table inet msp_oob >/dev/null 2>&1 && echo loaded || echo missing)"
echo "fwd=$(sysctl -n net.ipv4.conf.wg-oob.forwarding)$(sysctl -n net.ipv4.conf.vmbr91.forwarding)"
echo "ip_forward=$(sysctl -n net.ipv4.ip_forward)"
for v in 8220 8221; do
  echo "st_$v=$(qm status $v | awk '{print $2}')"
  echo "pool_$v=$(pvesh get /cluster/resources --type vm --output-format json | python3 -c "import json,sys; print(next((r.get('pool','') for r in json.load(sys.stdin) if r.get('vmid')==$v), ''))")"
  echo "fw_$v=$(grep -c -E '^(enable|ipfilter): 1' /etc/pve/firewall/$v.fw 2>/dev/null)/$(grep -cE '^policy_(in|out): DROP' /etc/pve/firewall/$v.fw 2>/dev/null)/$(qm config $v | grep -c '^net0:.*bridge=vmbr91.*firewall=1')"
done
EOF
)
record host.vmbr91_address 10.90.252.1/24 "$(val "$h" addr)"
record host.vmbr91_no_physical_port "" "$(val "$h" ports)"
record host.vmbr91_ipv6_off 1 "$(val "$h" ipv6_off)"
record host.acng_only_on_vmbr91 "10.90.252.1:3142" "$(val "$h" acng_listen)"
record host.acng_serves_debian 200 "$(val "$h" acng_debian)"
record host.acng_serves_debian_security 200 "$(val "$h" acng_security)"
record host.acng_serves_pbs 200 "$(val "$h" acng_pbs)"
record host.acng_refuses_ubuntu yes "$(case "$(val "$h" acng_ubuntu)" in (2*|3*) echo "no ($(val "$h" acng_ubuntu))" ;; (*) echo yes ;; esac)"
record host.acng_refuses_pve_repo yes "$(case "$(val "$h" acng_pve)" in (2*|3*) echo "no ($(val "$h" acng_pve))" ;; (*) echo yes ;; esac)"
record host.acng_refuses_other_sites yes "$(case "$(val "$h" acng_other)" in (2*|3*) echo "no ($(val "$h" acng_other))" ;; (*) echo yes ;; esac)"
record host.chrony_serves_vmbr91 1 "$(val "$h" chrony_allow)"
record host.msp_oob_loaded loaded "$(val "$h" msp_oob)"
record host.forwarding_wg_oob_vmbr91 11 "$(val "$h" fwd)"
record host.global_ip_forward_off 0 "$(val "$h" ip_forward)"
for v in 8220 8221; do
  record "vm$v.running" running "$(val "$h" "st_$v")"
  record "vm$v.pool" cloud-ref-hostplane "$(val "$h" "pool_$v")"
  record "vm$v.guest_firewall" "2/2/1" "$(val "$h" "fw_$v")"
done

# --- OpenTofu tokens can't reach the host plane (INV-02) --------------------------------
hdr=$(mktemp); chmod 600 "$hdr"
for u in tofu-tenant tofu-platform; do
  sec=$(security find-generic-password -s cloud-ref-pve -a "site-b/$u@pve!cloud-ref" -w 2>/dev/null)
  printf 'Authorization: PVEAPIToken=%s@pve!cloud-ref=%s\n' "$u" "$sec" > "$hdr"; sec=""
  perm() { curl -sk -m 10 -G -H @"$hdr" --data-urlencode "path=$1" https://10.90.253.2:8006/api2/json/access/permissions \
    | python3 -I -c 'import json,sys; d=(json.load(sys.stdin).get("data") or {}); print(",".join(sorted(k for v in d.values() for k in v)) or "none")'; }
  record "inv02.$u.vmbr91" none "$(perm /sdn/zones/localnetwork/vmbr91)"
  record "inv02.$u.hostplane_pool" none "$(perm /pool/cloud-ref-hostplane)"
  record "inv02.$u.pbs_b_vm" none "$(perm /vms/8220)"
done
rm -f "$hdr"

# --- inside the host-plane VMs ------------------------------------------------------------
for ip in 10.90.252.20 10.90.252.21; do
  n=$([ $ip = 10.90.252.20 ] && echo pbs-b || echo audit-sink-b)
  r=$(vsh $ip <<'EOF'
echo apt=$(apt-get update -q >/dev/null 2>&1 && echo ok || echo fail)
echo internet=$(curl -s -m5 -o /dev/null https://1.1.1.1 && echo open || echo blocked)
echo deb_direct=$(timeout 5 bash -c '</dev/tcp/151.101.2.132/80' 2>/dev/null && echo open || echo blocked)
echo host_api=$(timeout 4 bash -c '</dev/tcp/10.90.252.1/8006' 2>/dev/null && echo open || echo blocked)
echo host_ssh=$(timeout 4 bash -c '</dev/tcp/10.90.252.1/22' 2>/dev/null && echo open || echo blocked)
echo ntp=$(timedatectl show -p NTPSynchronized --value 2>/dev/null)
echo pbs=$(systemctl is-active proxmox-backup-proxy 2>/dev/null)
echo datastore=$(proxmox-backup-manager datastore list --output-format json 2>/dev/null | grep -c '"name":"cloud-ref"')
echo jr=$(systemctl is-active systemd-journal-remote.socket 2>/dev/null)
EOF
)
  record "$n.apt_through_cache" ok "$(val "$r" apt)"
  record "$n.no_direct_internet" blocked "$(val "$r" internet)"
  record "$n.no_direct_debian_mirror" blocked "$(val "$r" deb_direct)"
  record "$n.host_api_blocked" blocked "$(val "$r" host_api)"
  record "$n.host_ssh_blocked" blocked "$(val "$r" host_ssh)"
  record "$n.ntp_from_host" yes "$(val "$r" ntp)"
  if [ $n = pbs-b ]; then
    record pbs-b.proxy_active active "$(val "$r" pbs)"
    record pbs-b.datastore_cloud_ref 1 "$(val "$r" datastore)"
  else
    record audit-sink-b.journal_remote_socket active "$(val "$r" jr)"
  fi
done

# --- Test 3 step 7: E-01 through proxmox-firewall and msp_oob ----------------------------
drops() { echo "nft list chain inet msp_oob forward | sed -n 's/.*counter packets \\([0-9]*\\) .*msp_oob drop.*/\\1/p'" | bsh; }
c0=$(drops)
since=$(echo "date '+%Y-%m-%d %H:%M:%S'" | bsh)
a=$(ash <<'EOF'
echo pbs=$(curl -sk -m 8 -o /dev/null -w '%{http_code}' https://10.90.252.20:8007/)
echo jr=$(timeout 6 bash -c '</dev/tcp/10.90.252.21/19532' 2>/dev/null && echo open || echo blocked)
echo pbs_ssh=$(timeout 6 bash -c '</dev/tcp/10.90.252.20/22' 2>/dev/null && echo open || echo blocked)
echo audit_8007=$(timeout 6 bash -c '</dev/tcp/10.90.252.21/8007' 2>/dev/null && echo open || echo blocked)
EOF
)
record test3.step7.site_a_to_pbs_b_8007 200 "$(val "$a" pbs)"
record test3.step7.site_a_to_audit_sink_19532 open "$(val "$a" jr)"
record test3.step7.site_a_to_pbs_b_22_dropped blocked "$(val "$a" pbs_ssh)"
record test3.step7.site_a_to_audit_sink_8007_dropped blocked "$(val "$a" audit_8007)"
record test3.step7.operator_to_pbs_b_8007 200 "$(curl -sk -m 8 -o /dev/null -w '%{http_code}' https://10.90.252.20:8007/)"
record test3.step7.operator_to_audit_sink_19532_dropped blocked "$(nc -G 5 -w 5 -z 10.90.252.21 19532 >/dev/null 2>&1 && echo open || echo blocked)"
record test3.step7.operator_to_pbs_b_22_dropped blocked "$(nc -G 5 -w 5 -z 10.90.252.20 22 >/dev/null 2>&1 && echo open || echo blocked)"
sleep 2
c1=$(drops)
logged=$(echo "journalctl -k -q --since '$since' | grep -c 'msp_oob drop: '" | bsh)
record test3.step7.msp_oob_drop_counter_rose yes "$([ "${c1:-0}" -gt "${c0:-0}" ] 2>/dev/null && echo yes || echo "no (${c0:-?} -> ${c1:-?})")"
record test3.step7.msp_oob_drops_logged yes "$([ "${logged:-0}" -ge 3 ] 2>/dev/null && echo yes || echo "no (${logged:-0})")"

# --- audit stream: hosts seal their own journals (F-34), audit-sink-b holds the copy ---
mark="cloud-ref-hostplane-check-$stamp"
up_a=$(echo "logger -t cloud-ref-check '$mark site-a'; systemctl is-active systemd-journal-upload" | ash)
up_b=$(echo "logger -t cloud-ref-check '$mark site-b'; systemctl is-active systemd-journal-upload" | bsh)
record audit.site_a_upload_active active "$(printf '%s\n' "$up_a" | tail -1)"
record audit.site_b_upload_active active "$(printf '%s\n' "$up_b" | tail -1)"
i=0; m=0
while [ $i -lt 12 ]; do
  m=$(echo "journalctl -q -D /var/log/journal/remote -t cloud-ref-check --since '-10min' 2>/dev/null | grep -c '$mark site-'" | vsh 10.90.252.21)
  [ "${m:-0}" -ge 2 ] && break; sleep 5; i=$((i + 1))
done
record audit.both_hosts_arrive_on_sink 2 "${m:-0}"
record audit.sink_files_per_host yes "$(n=$(echo 'ls /var/log/journal/remote/*.journal 2>/dev/null | wc -l' | vsh 10.90.252.21); [ "${n:-0}" -ge 2 ] && echo yes || echo "no (${n:-0})")"
# Each host (F-60): the active system journal is sealed (not verified: it is being written);
# every closed sealed file verifies with that host's offline key from the Keychain (piped in:
# bash -s reads its script line by line, so `read` takes the key line; journalctl accepts the
# key only as an argument, on the host). systemd 257's journald writes a repeated same-epoch
# tag when it closes a file mid-interval, which journalctl --verify rejects (SEALED_CONTINUOUS,
# systemd#28886); such a file is accepted only if the error is exactly that repeated epoch
# (N vs N, not a gap), on the file's last tag, every earlier tag verified, and nothing else.
# Then the independent test: every entry the host wrote between 3 h and 10 min ago is on
# audit-sink-b, unchanged (timestamp, identifier, message hash).
for s in a b; do
  key=$(security find-generic-password -s cloud-ref-fss -a "site-$s/host" -w 2>/dev/null)
  if [ -z "$key" ]; then
    record "audit.site_${s}_fss_verify" "key in Keychain" "no key (lab/workstation/fetch-fss-key.sh site-$s)"
    continue
  fi
  vr=$( { echo 'read -r k'; printf '%s\n' "$key"
          cat <<'EOF'
d=/var/log/journal/$(cat /etc/machine-id)
echo machine_id=$(cat /etc/machine-id)
echo active_sealed=$(journalctl --header --file "$d/system.journal" 2>/dev/null | grep -c 'Compatible flags:.*SEALED')
n=0; ok=0; tol=0; bad=0
for f in "$d"/system@*.journal; do
  hdr=$(journalctl --header --file "$f" 2>/dev/null)
  printf '%s\n' "$hdr" | grep -q 'Compatible flags:.*SEALED' || continue
  printf '%s\n' "$hdr" | grep -q '^State: ARCHIVED' || continue
  n=$((n + 1))
  out=$(SYSTEMD_LOG_LEVEL=debug journalctl --verify --verify-key="$k" --file "$f" 2>&1); rc=$?
  if [ $rc = 0 ]; then ok=$((ok + 1)); continue; fi
  tags=$(printf '%s\n' "$hdr" | sed -n 's/^Tag objects: //p')
  last=$(printf '%s\n' "$out" | sed -n 's/.*Checking tag \([0-9]*\)\.\.\..*/\1/p' | tail -1)
  errs=$(printf '%s\n' "$out" | grep -vE 'Checking tag [0-9]+\.\.\.|^PASS|^FAIL:|File corruption detected|has sealing enabled|^[0-9a-f]+: Epoch sequence not continuous' | grep -ciE 'error|invalid|fail|corrupt|mismatch|tamper|not continuous')
  rep=$(printf '%s\n' "$out" | grep -cE '^[0-9a-f]+: Epoch sequence not continuous \(([0-9]+) vs \1\)$')
  if [ "$rep" = 1 ] && [ "$errs" = 0 ] && [ -n "$last" ] && [ "$tags" = $((last + 1)) ]; then
    tol=$((tol + 1)); echo "tolerated $(basename "$f" | cut -c1-24) last-tag $tags"
  else
    bad=$((bad + 1)); echo "badfile $(basename "$f" | cut -c1-24) rc=$rc tags=$tags last=$last rep=$rep other=$errs"
  fi
done
k=
echo closed_sealed=$n
echo ok=$ok
echo tolerated=$tol
echo bad=$bad
EOF
        } | if [ $s = a ]; then ash; else bsh; fi)
  key=""
  record "audit.site_${s}_active_journal_sealed" 1 "$(val "$vr" active_sealed)"
  record "audit.site_${s}_closed_sealed_files_verify" "0 bad" "$(val "$vr" bad) bad"
  note() { printf '        %s\n' "$1"; }
  note "site-$s: closed sealed files $(val "$vr" closed_sealed): $(val "$vr" ok) clean, $(val "$vr" tolerated) with the repeated final epoch (F-60)"
  printf '%s\n' "$vr" | grep '^badfile' | sed 's/^/        /'
  # Sink cross-check: host entries [now-3h, now-10min] all on audit-sink-b, unchanged.
  mid=$(val "$vr" machine_id); now=$(date +%s); from=$((now - 10800)); to=$((now - 600))
  keys='
import hashlib, json, sys
mid = sys.argv[1] if len(sys.argv) > 1 else None
for l in sys.stdin:
    e = json.loads(l)
    if mid and e.get("_MACHINE_ID") != mid: continue
    m = e.get("MESSAGE", "")
    if isinstance(m, list): m = bytes(m).decode("utf-8", "replace")
    print(e["__REALTIME_TIMESTAMP"], hashlib.sha256(("%s|%s" % (e.get("SYSLOG_IDENTIFIER", ""), m)).encode()).hexdigest()[:20])'
  hk=$(printf '%s\n' "journalctl --system --since @$from --until @$to -o json --output-fields=MESSAGE,SYSLOG_IDENTIFIER | python3 -c '$keys'" | if [ $s = a ]; then ash; else bsh; fi | sort -u)
  # Per host file (remote-<sender>.journal): a merged `-D` query over both hosts' files returned
  # one host's entries or the other's depending on the requested fields.
  src=$([ $s = a ] && echo 10.90.253.1 || echo 10.90.252.1)
  sk=$(printf '%s\n' "journalctl --file '/var/log/journal/remote/remote-$src*.journal' --since @$from --until @$to -o json --output-fields=MESSAGE,SYSLOG_IDENTIFIER,_MACHINE_ID | python3 -c '$keys' $mid" | vsh 10.90.252.21 | sort -u)
  hn=$(printf '%s\n' "$hk" | grep -c .); miss=$(comm -23 <(printf '%s\n' "$hk") <(printf '%s\n' "$sk") | grep -c .)
  note "site-$s: $hn distinct host entries in the last 3 h (up to 10 min ago) compared with the sink copy"
  record "audit.site_${s}_entries_on_sink_unchanged" "yes" "$([ "${hn:-0}" -gt 0 ] && [ "$miss" = 0 ] && echo yes || echo "no ($miss of $hn missing or different)")"
done

printf '{"test":"hostplane","timestamp":"%s","checks":[%s],"pass":%s}\n' "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
