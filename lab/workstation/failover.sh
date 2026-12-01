#!/usr/bin/env bash
# failover.sh: operator-triggered DR of the public ingress names (card dmz-ingress-site-b).
#
#   lab/workstation/failover.sh status                state, DNS, DR copies, both sites' answers
#   lab/workstation/failover.sh to-b [--fresh]        restore both tenants on Site B, check, DNS -> B
#   lab/workstation/failover.sh to-a                  check Site A, DNS -> A
#   lab/workstation/failover.sh cleanup [--force]     remove the DR copies (after the DNS TTL)
#   lab/workstation/failover.sh restore [--fresh]     drill parts: restore only,
#   lab/workstation/failover.sh check a|b             answer of one site from the third location,
#   lab/workstation/failover.sh dns-test              rewrite the A records unchanged (token proof)
#
# Restore (as V-08): for each tenant the newest backup on pbs-b is restored on pve-site-b with
# Site A's client key from the operator's escrow (Keychain cloud-ref-pbs-key / site-a/<tenant>)
# through a temporary storage that uses Site B's DR token for that tenant (DatastoreReader on its
# namespace only); storage and key copy are removed right after the restore. The copy is
# re-addressed into its DR VLAN (A: 10.90.210.21 on vnetadr, B: 10.90.220.21 on vnetbdr) and gets
# a hypervisor firewall that admits only dmz-proxy-b on its ingress port before it boots.
# Tenant A's copy brings its own key and certificate (C3: TLS still ends on the tenant VM, and
# failover needs no certificate issuance); dmz-proxy-b terminates tenant B with its own key.
# --fresh backs both tenants up on Site A first (drills; in a real loss the nightly backup counts).
# DNS: app-a/app-b A records at deSEC switch only after the target answers correctly from the
# third location (NTFY_SSH box), never from the workstation's LAN (hairpin). TTL 3600 s: clients
# can keep the old address up to an hour, so cleanup waits that long after a failback.
# Data written on the DR copies is not carried back (the demo endpoints are stateless). Bash 3.2.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
[ -n "${SSH_AUTH_SOCK:-}" ] || SSH_AUTH_SOCK=$(launchctl getenv SSH_AUTH_SOCK 2>/dev/null)
export SSH_AUTH_SOCK
: "${INGRESS_DOMAIN:?}" "${INGRESS_ZONE:?}" "${SITE_A_EDGE_WAN_ADDR:?}" "${SITE_B_WG_ENDPOINT:?}" "${NTFY_SSH:?}" "${SITE_B_VM_STORAGE:?}"
IP_A=${SITE_A_EDGE_WAN_ADDR%/*}; IP_B=${SITE_B_WG_ENDPOINT%:*}
SUB=${INGRESS_DOMAIN%."$INGRESS_ZONE"}
TTL=3600
state="$HOME/Library/Application Support/cloud-ref/failover-state"
mkdir -p "$(dirname "$state")"
# tenant -> source VMID, DR VMID, VNet, DR net, ingress port
spec() { case "$1" in tenant-a) echo "8121 8231 vnetadr 10.90.210 8443" ;; tenant-b) echo "8122 8241 vnetbdr 10.90.220 8008" ;; esac; }

hosta() { local s="sudo -n "; [ "${SITE_A_SSH%@*}" = root ] && s=""; ssh -o BatchMode=yes "$SITE_A_SSH" "${s}bash -s" 2>&1; }
hostb() { local s="sudo -n "; [ "${SITE_B_SSH%@*}" = root ] && s=""; ssh -o BatchMode=yes "$SITE_B_SSH" "${s}bash -s" 2>&1; }
ext() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$NTFY_SSH" bash -s 2>&1; }

dns() { # get | set <ip> | rewrite: A records of app-a/app-b at deSEC
  security find-generic-password -s cloud-ref-desec -a token -w | CR_ZONE="$INGRESS_ZONE" CR_SUB="$SUB" python3 -I -c '
import json, os, sys, urllib.request
t = sys.stdin.read().strip(); z = os.environ["CR_ZONE"]; mode = sys.argv[1]
h = {"Authorization": "Token " + t, "Content-Type": "application/json"}
subs = ["%s.%s" % (n, os.environ["CR_SUB"]) for n in ("app-a", "app-b")]
def get(sn):
    r = urllib.request.urlopen(urllib.request.Request("https://desec.io/api/v1/domains/%s/rrsets/%s/A/" % (z, sn), headers=h), timeout=20)
    return json.load(r)["records"]
cur = {s: get(s) for s in subs}
if mode == "get":
    print(" ".join(",".join(cur[s]) for s in subs)); sys.exit(0)
ip = sys.argv[2] if mode == "set" else None
body = [{"subname": s, "type": "A", "ttl": 3600, "records": [ip] if ip else cur[s]} for s in subs]
urllib.request.urlopen(urllib.request.Request("https://desec.io/api/v1/domains/%s/rrsets/" % z, data=json.dumps(body).encode(), headers=h, method="PATCH"), timeout=20)
print(" ".join(",".join(get(s)) for s in subs))' "$@"
}

check() { # a|b -> per name "<name> <first word of the body>" or "<name> FAIL ...", from the third location
  local ip; ip=$IP_A; [ "$1" = b ] && ip=$IP_B
  { echo "D=$INGRESS_DOMAIN IP=$ip"; cat <<'REMOTE'
for n in app-a app-b; do
  b=$(curl -sS -m 15 --resolve "$n.$D:443:$IP" "https://$n.$D/" 2>&1) && echo "$n $(printf '%s' "$b" | cut -d: -f1 | cut -d. -f1)" || echo "$n FAIL $(printf '%s' "$b" | head -1 | cut -c1-80)"
done
REMOTE
  } | ext
}

dr_present() { hostb <<'REMOTE'
for v in 8231 8241; do qm status $v >/dev/null 2>&1 && echo "$v $(qm config $v | sed -n 's/^name: //p') $(qm status $v | cut -d' ' -f2)"; done; true
REMOTE
}

restore_script() { # tenant src dr vnet net port -> remote script (reads the key first)
  cat <<REMOTE
set -u
RS=pbs-dr-$1; DR=$3
if qm status \$DR >/dev/null 2>&1; then k=; echo "already=\$(qm config \$DR | sed -n 's/^name: //p')"; exit 0; fi
fp=\$(awk '/^pbs: pbs-$1\$/ {f=1} f && \$1 == "fingerprint" {print \$2; exit}' /etc/pve/storage.cfg)
[ -n "\$fp" ] || { k=; echo "error=no storage pbs-$1 on Site B (pbs-keys.sh site-b)"; exit 1; }
pvesm add pbs \$RS --server 10.90.252.20 --datastore cloud-ref --namespace $1 --username 'cloudref-site-b@pbs!$1' --fingerprint "\$fp" --content backup --disable 1 >/dev/null
( umask 077; cp /etc/pve/priv/storage/pbs-$1.pw /etc/pve/priv/storage/\$RS.pw; printf '%s' "\$k" | base64 -d > /etc/pve/priv/storage/\$RS.enc ); k=
pvesm set \$RS --disable 0 >/dev/null
t0=\$(date +%s)
vol=\$(pvesm list \$RS --vmid $2 | awk 'NR > 1 {print \$1}' | sort | tail -1)
echo "backup=\${vol##*/}"
qmrestore "\$vol" \$DR --storage $SITE_B_VM_STORAGE --unique 1 >/tmp/cloud-ref-failover-$1.log 2>&1; rc=\$?
pvesm remove \$RS >/dev/null 2>&1; rm -f /etc/pve/priv/storage/\$RS.enc /etc/pve/priv/storage/\$RS.pw
[ \$rc = 0 ] || { echo "error=qmrestore rc=\$rc: \$(tail -1 /tmp/cloud-ref-failover-$1.log)"; exit 1; }
rm -f /tmp/cloud-ref-failover-$1.log
mac=\$(qm config \$DR | sed -n 's/^net0: virtio=\([0-9A-F:]*\),.*/\1/p')
qm set \$DR --name $1-dr-01 --onboot 0 --tags "cloud-ref;dr;$1" --net0 "virtio=\$mac,bridge=$4,firewall=1" \
  --ipconfig0 "ip=$5.21/24,gw=$5.1" --nameserver $5.1 --searchdomain msp.internal >/dev/null
printf '%s\n' '# cloud-ref DR copy of $1 (failover.sh): ingress from dmz-proxy-b only' \
  '[OPTIONS]' 'enable: 1' 'ipfilter: 1' 'macfilter: 1' 'dhcp: 0' 'ndp: 0' 'radv: 0' 'policy_in: DROP' 'policy_out: DROP' '' \
  '[IPSET ipfilter-net0]' '$5.21' '' \
  '[RULES]' \
  'IN ACCEPT -i net0 -source 10.90.202.10 -p tcp -dport $6' \
  'IN ACCEPT -i net0 -source $5.1 -p tcp -dport 22' \
  'OUT ACCEPT -i net0 -dest $5.1 -p udp -dport 53' \
  'OUT ACCEPT -i net0 -dest $5.1 -p tcp -dport 53' \
  'OUT ACCEPT -i net0 -dest $5.1 -p udp -dport 123' > /etc/pve/firewall/\$DR.fw
qm start \$DR >/dev/null 2>&1 || { echo "error=start failed"; exit 1; }
for i in \$(seq 1 60); do qm agent \$DR ping >/dev/null 2>&1 && break; sleep 5; done
qm agent \$DR ping >/dev/null 2>&1 && echo agent=yes || echo agent=no
echo restore_s=\$(( \$(date +%s) - t0 ))
REMOTE
}

restore() { # [--fresh]
  local t keyb64 r
  if [ "${1:-}" = --fresh ]; then
    echo "==> fresh backups on Site A"
    hosta <<'REMOTE' | sed 's/^/    /'
for v in 8121 8122; do s=pbs-tenant-a; [ $v = 8122 ] && s=pbs-tenant-b
  vzdump $v --storage $s --mode snapshot --quiet 1 >/dev/null 2>&1 && echo "$v -> $s ok" || echo "$v -> $s FAILED"; done
REMOTE
  fi
  for t in tenant-a tenant-b; do
    # shellcheck disable=SC2046
    set -- $(spec $t)
    echo "==> restore $t on Site B ($2, $3, $4.21)"
    keyb64=$(security find-generic-password -s cloud-ref-pbs-key -a "site-a/$t" -w 2>/dev/null) || { echo "    no escrowed key site-a/$t" >&2; return 1; }
    # bash -s reads line by line: the read comes first, then the key line it consumes.
    r=$( { echo 'read -r k'; printf '%s\n' "$keyb64"; restore_script "$t" "$1" "$2" "$3" "$4" "$5"; } | hostb)
    keyb64=""
    printf '%s\n' "$r" | sed 's/^/    /'
    if printf '%s\n' "$r" | grep -q '^error='; then return 1; fi
  done
  return 0
}

wait_b() { # until dmz-proxy-b reaches both DR copies (cloud-init re-addresses them on first boot)
  local i=0 out=""
  while [ $i -lt 36 ]; do
    out=$(check b)
    if printf '%s\n' "$out" | grep -q '^app-a tenant-a-dr-01$' && printf '%s\n' "$out" | grep -q '^app-b tenant-b-dr-01$'; then
      printf '%s\n' "$out" | sed 's/^/    /'; return 0
    fi
    sleep 10; i=$((i + 1))
  done
  printf '%s\n' "$out" | sed 's/^/    /'; return 1
}

cmd=${1:-status}
case "$cmd" in
  status)
    echo "state:   $(cat "$state" 2>/dev/null || echo 'site=a (no failover recorded)')"
    echo "dns:     $(dns get | sed "s/$IP_A/site-a/g; s/$IP_B/site-b/g")"
    echo "dr:      $(dr_present | tr '\n' ';')"
    echo "site a:  $(check a | tr '\n' ';')"
    echo "site b:  $(check b | tr '\n' ';')" ;;
  check) check "${2:?a|b}" ;;
  dns-test) dns rewrite >/dev/null && echo "A records rewritten unchanged: $(dns get | sed "s/$IP_A/site-a/g; s/$IP_B/site-b/g")" ;;
  restore) restore "${2:-}" && wait_b ;;
  to-b)
    restore "${2:-}" || { echo "==> restore failed; DNS unchanged" >&2; exit 1; }
    echo "==> Site B from the third location"
    wait_b || { echo "==> Site B does not answer correctly; DNS unchanged" >&2; exit 1; }
    echo "==> DNS -> Site B: $(dns set "$IP_B" | sed "s/$IP_B/site-b/g")"
    echo "site=b since=$(date +%s)" > "$state"
    echo "==> failed over; clients follow within the TTL ($TTL s)" ;;
  to-a)
    echo "==> Site A from the third location"
    out=$(check a); printf '%s\n' "$out" | sed 's/^/    /'
    if ! { printf '%s\n' "$out" | grep -q '^app-a tenant-a-app-01$' && printf '%s\n' "$out" | grep -q '^app-b tenant-b-app-01$'; }; then
      echo "==> Site A does not answer correctly; DNS unchanged" >&2; exit 1
    fi
    echo "==> DNS -> Site A: $(dns set "$IP_A" | sed "s/$IP_A/site-a/g")"
    echo "site=a since=$(date +%s)" > "$state"
    echo "==> failed back; remove the DR copies after the TTL: $0 cleanup" ;;
  cleanup)
    cur=$(dns get)
    case "$cur" in *"$IP_B"*) [ "${2:-}" = --force ] || { echo "DNS still points at Site B; refusing (--force for drills)" >&2; exit 1; } ;; esac
    since=$(sed -n 's/.*since=\([0-9]*\).*/\1/p' "$state" 2>/dev/null || true)
    if [ "${2:-}" != --force ] && [ -n "$since" ] && [ $(( $(date +%s) - since )) -lt $((TTL + 60)) ]; then
      echo "failback was $(( $(date +%s) - since )) s ago; cached clients may still use Site B until $((TTL + 60)) s (--force to override)" >&2; exit 1
    fi
    hostb <<'REMOTE' | sed 's/^/    /'
for v in 8231 8241; do
  qm status $v >/dev/null 2>&1 || continue
  qm stop $v --skiplock 1 >/dev/null 2>&1; qm destroy $v --purge 1 --skiplock 1 >/dev/null 2>&1 && echo "removed $v"
  rm -f /etc/pve/firewall/$v.fw
done
for s in pbs-dr-tenant-a pbs-dr-tenant-b; do pvesm remove $s >/dev/null 2>&1; rm -f /etc/pve/priv/storage/$s.enc /etc/pve/priv/storage/$s.pw; done
left=""; for v in 8231 8241; do qm status $v >/dev/null 2>&1 && left="$left $v"; done
echo "dr copies left:${left:- none}"
REMOTE
    ;;
  *) echo "usage: $0 status|to-b [--fresh]|to-a|cleanup [--force]|restore [--fresh]|check a|b|dns-test" >&2; exit 2 ;;
esac
