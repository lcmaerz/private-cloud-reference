#!/usr/bin/env bash
# failover-check.sh: DR of the public ingress on Site B (card dmz-ingress-site-b, V-10).
#
#   lab/verify/failover-check.sh
#
# Everything as lab/workstation/failover.sh to-b does it, except the DNS switch (a real switch
# would send cached clients to Site B for up to the TTL after the drill):
#  1. before: DNS at Site A, no DR copies, Site B's proxy answers without them (C3 closed,
#     C2 503 from the proxy with a valid certificate), all seen from the third location;
#  2. fresh backups on Site A, both tenants restored on Site B from the escrowed keys, re-addressed
#     into their DR VLANs behind their own hypervisor firewall, booted;
#  3. from the third location through Site B's public address: app-a ends on tenant-a-dr-01 with
#     the leaf of tenant-a-app-01 (the copy's own key; none on dmz-proxy-b matches it), app-b on
#     tenant-b-dr-01 behind dmz-proxy-b's own leaf (not dmz-proxy-a's); RTO from the restore start
#     to both names answering; edge-gw-b's counters rose;
#  4. the deSEC token can rewrite both A records (unchanged: still Site A);
#  5. cleanup: DR copies, temporary storages and Site A's keys gone from Site B.
# Writes evidence/failover-<timestamp>.json (local, gitignored). Bash 3.2.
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
out="evidence/failover-$stamp.json"
json_escape() { printf '%s' "$1" | tr -d '\r' | tr '\n' ' ' | sed 's/\\/\\\\/g; s/"/\\"/g'; }
checks=""; all_pass=true; notes=""
record() { # name expected actual
  pass=false; [ "$2" = "$3" ] && pass=true
  [ -n "$checks" ] && checks="$checks,"
  checks="$checks{\"name\":\"$1\",\"expected\":\"$(json_escape "$2")\",\"actual\":\"$(json_escape "$3")\",\"pass\":$pass}"
  if [ "$pass" = true ]; then printf '  PASS  %s\n' "$1"; else printf '  FAIL  %s (expected %s, got %s)\n' "$1" "$2" "$3"; all_pass=false; fi
}
note() { notes="$notes $1;"; printf '        %s\n' "$1"; }
on() { # inventory host, script -> stdout (root)
  ansible "$1" -b -m ansible.builtin.shell -a "$2" -o </dev/null 2>/dev/null \
    | sed -n 's/^[^|]* | [A-Z]* | rc=[0-9]* | (stdout) //p' | sed 's/\\n/\n/g' | sed 's/ (stderr) .*//'
}
hostb() { local s="sudo -n "; [ "${SITE_B_SSH%@*}" = root ] && s=""; ssh -o BatchMode=yes "$SITE_B_SSH" "${s}bash -s" 2>&1; }
ext() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$NTFY_SSH" bash -s 2>&1; }
fo="$repo/lab/workstation/failover.sh"
D=${INGRESS_DOMAIN:?}; IP_A=${SITE_A_EDGE_WAN_ADDR%/*}; IP_B=${SITE_B_WG_ENDPOINT%:*}
counter() { on edge-gw-b "nft -j list counter inet msp-edge $1 | python3 -c 'import json,sys; print([o[\"counter\"][\"packets\"] for o in json.load(sys.stdin)[\"nftables\"] if \"counter\" in o][0])'"; }
probe() { # name -> "<http code> <first word of the body>" through Site B, from the third location
  printf 'n=%s.%s; ip=%s\n%s\n' "$1" "$D" "$IP_B" 'b=$(curl -s -m 15 --resolve "$n:443:$ip" "https://$n/" -w "\n%{http_code}" 2>/dev/null); echo "$(printf "%s" "$b" | tail -1) $(printf "%s" "$b" | head -1 | cut -d: -f1 | cut -d. -f1)"' | ext
}
leaf() { # name -> sha256 of the leaf Site B serves, from the third location
  printf 'n=%s.%s; ip=%s\n%s\n' "$1" "$D" "$IP_B" 'echo | timeout 15 openssl s_client -connect "$ip:443" -servername "$n" 2>/dev/null | openssl x509 -outform DER 2>/dev/null | sha256sum | cut -c1-64' | ext
}
cleanup() { "$fo" cleanup --force >/dev/null 2>&1; }
trap cleanup EXIT INT TERM

echo "==> 1. Before: DNS at Site A, no DR copies"
record dns.at_site_a "$IP_A $IP_A" "$(dig +short @ns1.desec.io "app-a.$D" A | tail -1) $(dig +short @ns1.desec.io "app-b.$D" A | tail -1)"
record dr.none_before "" "$(hostb <<'EOF'
for v in 8231 8241; do qm status $v >/dev/null 2>&1 && echo -n "$v "; done; true
EOF
)"
record b.c3_closed_without_copy "000 " "$(probe app-a)"
record b.c2_503_without_copy "503 <html><body><h1>503 Service Unavailable</h1>" "$(probe app-b)"
c0_wan=$(counter wan_to_dmz); c0_a=$(counter dmz_to_tenant_a); c0_b=$(counter dmz_to_tenant_b)

echo "==> 2. Restore both tenants on Site B (fresh backups on Site A first)"
t0=$(date +%s)
"$fo" restore --fresh > "evidence/.failover-$stamp.log" 2>&1; rc=$?
sed 's/^/      /' "evidence/.failover-$stamp.log" | grep -vE '^\s*$'
rto=$(( $(date +%s) - t0 ))
record restore.both_answer_through_b 0 "$rc"
record restore.backups_fresh "8121 -> pbs-tenant-a ok 8122 -> pbs-tenant-b ok" "$(grep -E '^ +812[12] -> ' "evidence/.failover-$stamp.log" | sed 's/^ *//' | tr '\n' ' ' | sed 's/ $//')"
rm -f "evidence/.failover-$stamp.log"
note "RTO (fresh backups + restore + boot + both names answering at Site B): $rto s"
record rto.under_15_min yes "$([ $rc = 0 ] && [ $rto -lt 900 ] && echo yes || echo "no ($rto s)")"
fw=$(hostb <<'EOF'
for v in 8231 8241; do
  echo "$v $(qm config $v | sed -n 's/^net0: .*bridge=\([a-z0-9]*\).*/\1/p') $(grep -c '^IN ACCEPT' /etc/pve/firewall/$v.fw) $(sed -n '/^\[IPSET ipfilter-net0\]/{n;p}' /etc/pve/firewall/$v.fw) $(sed -n 's/^policy_out: //p' /etc/pve/firewall/$v.fw) onboot=$(qm config $v | sed -n 's/^onboot: //p')"
done
EOF
)
record dr.tenant_a_copy "8231 vnetadr 2 10.90.210.21 DROP onboot=0" "$(printf '%s\n' "$fw" | grep '^8231')"
record dr.tenant_b_copy "8241 vnetbdr 2 10.90.220.21 DROP onboot=0" "$(printf '%s\n' "$fw" | grep '^8241')"

echo "==> 3. Through Site B's public address, from the third location"
record b.app_a_on_dr_copy "200 tenant-a-dr-01" "$(probe app-a)"
record b.app_b_on_dr_copy "200 tenant-b-dr-01" "$(probe app-b)"
leaf_a=$(on tenant-a-app-01 "openssl x509 -in /etc/pki/tls/certs/cloud-ref-ingress-app-a.crt -outform DER | sha256sum | cut -c1-64")
record b.c3_leaf_is_tenant_cert "$leaf_a" "$(leaf app-a)"
pub_a=$(on tenant-a-app-01 "openssl pkey -in /etc/pki/tls/private/cloud-ref-ingress-app-a.key -pubout | base64 -w0")
record b.c3_no_matching_key_on_proxy_b 0 "$(on dmz-proxy-b "w=\$(echo $pub_a | base64 -d); n=0; for f in \$(grep -rlsI -- 'PRIVATE KEY' /etc /root /var/lib/haproxy /home 2>/dev/null); do [ \"\$(openssl pkey -in \$f -pubout 2>/dev/null)\" = \"\$w\" ] && n=\$((n+1)); done; echo \$n")"
leaf_bb=$(on dmz-proxy-b "openssl x509 -in /etc/pki/tls/certs/cloud-ref-ingress-app-b-site-b.crt -outform DER | sha256sum | cut -c1-64")
leaf_ba=$(on dmz-proxy-a "openssl x509 -in /etc/pki/tls/certs/cloud-ref-ingress-app-b.crt -outform DER | sha256sum | cut -c1-64")
record b.c2_leaf_is_proxy_b_cert "$leaf_bb" "$(leaf app-b)"
record b.c2_proxies_hold_different_keys yes "$([ -n "$leaf_ba" ] && [ "$leaf_ba" != "$leaf_bb" ] && echo yes || echo no)"
record counter.b_wan_to_dmz_rose yes "$([ "$(counter wan_to_dmz)" -gt "$c0_wan" ] && echo yes || echo no)"
record counter.b_dmz_to_tenant_a_rose yes "$([ "$(counter dmz_to_tenant_a)" -gt "$c0_a" ] && echo yes || echo no)"
record counter.b_dmz_to_tenant_b_rose yes "$([ "$(counter dmz_to_tenant_b)" -gt "$c0_b" ] && echo yes || echo no)"

echo "==> 4. DNS switch path (token rewrites both records unchanged)"
r=$("$fo" dns-test 2>&1)
record dns.rewrite_ok_still_site_a "A records rewritten unchanged: site-a site-a" "$(printf '%s' "$r" | sed "s/$IP_A/site-a/g; s/$IP_B/site-b/g")"

echo "==> 5. Cleanup"
cleanup; trap - EXIT INT TERM
r=$(hostb <<'EOF'
echo vms=$(for v in 8231 8241; do qm status $v >/dev/null 2>&1 && echo -n "$v "; done)
echo storages=$(grep -c '^pbs: pbs-dr-' /etc/pve/storage.cfg)
echo keys=$(ls /etc/pve/priv/storage/pbs-dr-*.enc 2>/dev/null | wc -l)
echo fw=$(ls /etc/pve/firewall/8231.fw /etc/pve/firewall/8241.fw 2>/dev/null | wc -l)
EOF
)
record cleanup.dr_copies_gone "vms=" "$(printf '%s\n' "$r" | grep '^vms=' | sed 's/ *$//')"
record cleanup.temp_storages_gone 0 "$(printf '%s\n' "$r" | sed -n 's/^storages=//p')"
record cleanup.site_a_keys_gone_from_b 0 "$(printf '%s\n' "$r" | sed -n 's/^keys=//p')"
record cleanup.dr_firewalls_gone 0 "$(printf '%s\n' "$r" | sed -n 's/^fw=//p')"

printf '{"test":"failover","timestamp":"%s","notes":"%s","checks":[%s],"pass":%s}\n' "$ts" "$(json_escape "${notes# }")" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"; exit 1
