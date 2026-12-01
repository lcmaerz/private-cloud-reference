#!/usr/bin/env bash
# ingress-check.sh: public DMZ ingress on Site A (card dmz-ingress, S-03).
#
#   lab/verify/ingress-check.sh
#
# From the workstation over the internet (SITE_A_INGRESS_OPEN=1) and inside the kit:
#  1. names: app-a/app-b at deSEC's authoritative servers = edge-gw-a's WAN address;
#  2. C3 passthrough: app-a's served leaf = the certificate on tenant-a-app-01, its key exists
#     only there (no private key on dmz-proxy-a matches it), the chain validates, the client
#     address reaches the tenant (PROXY protocol); C2 termination: app-b's leaf = the proxy's,
#     tenant B sees the client address (X-Forwarded-For); HSTS on both;
#  3. nothing else answers: unknown SNI, no SNI and non-TLS get no certificate; WAN tcp/80, 22,
#     8443, 8006 closed; a burst over the per-source connection limit is cut, then recovers;
#  4. the DMZ is a dead end: dmz-proxy-a reaches no WAN (its hypervisor firewall stops it before
#     edge-gw-a, whose counted VLAN 102 WAN drop is loaded too), no SSH or receiver anywhere; tenants reach neither each other's ingress port nor the proxy;
#  5. counters wan_to_dmz, dmz_to_tenant_a, dmz_to_tenant_b rose; certificates > 21 days left.
# Writes evidence/ingress-<timestamp>.json (local, gitignored). Bash 3.2.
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
out="evidence/ingress-$stamp.json"
json_escape() { printf '%s' "$1" | tr -d '\r' | tr '\n' ' ' | sed 's/\\/\\\\/g; s/"/\\"/g'; }
checks=""; all_pass=true
record() { # name expected actual
  pass=false; [ "$2" = "$3" ] && pass=true
  [ -n "$checks" ] && checks="$checks,"
  checks="$checks{\"name\":\"$1\",\"expected\":\"$(json_escape "$2")\",\"actual\":\"$(json_escape "$3")\",\"pass\":$pass}"
  if [ "$pass" = true ]; then printf '  PASS  %s\n' "$1"; else printf '  FAIL  %s (expected %s, got %s)\n' "$1" "$2" "$3"; all_pass=false; fi
}
on() { # inventory host, script -> stdout (root)
  ansible "$1" -b -m ansible.builtin.shell -a "$2" -o </dev/null 2>/dev/null \
    | sed -n 's/^[^|]* | [A-Z]* | rc=[0-9]* | (stdout) //p' | sed 's/\\n/\n/g' | sed 's/ (stderr) .*//'
}
D=${INGRESS_DOMAIN:?INGRESS_DOMAIN in .env}; wan=${SITE_A_EDGE_WAN_ADDR%/*}
A=app-a.$D; B=app-b.$D
counter() { on edge-gw-a "nft -j list counter inet msp-edge $1 | python3 -c 'import json,sys; print([o[\"counter\"][\"packets\"] for o in json.load(sys.stdin)[\"nftables\"] if \"counter\" in o][0])'"; }
# TLS probe from the workstation: leaf sha256 (no verification here; curl checks the chain) or closed.
tls() { # ip sni|- -> sha256 of the leaf, or closed
  python3 -I - "$1" "$2" <<'PY'
import hashlib, socket, ssl, sys
ip, sni = sys.argv[1], sys.argv[2]
c = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT); c.check_hostname = False; c.verify_mode = ssl.CERT_NONE
try:
    with socket.create_connection((ip, 443), timeout=8) as s:
        with c.wrap_socket(s, server_hostname=None if sni == "-" else sni) as t:
            print(hashlib.sha256(t.getpeercert(binary_form=True)).hexdigest())
except Exception:
    print("closed")
PY
}
tcp_open() { python3 -I -c 'import socket,sys
try: socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=4).close(); print("open")
except Exception: print("closed")' "$1" "$2"; }
inside() { # host ip port -> open|closed (from that VM)
  on "$1" "timeout 4 bash -c '</dev/tcp/$2/$3' >/dev/null 2>&1 && echo open || echo closed"; }

echo "==> 1. Public names (deSEC authoritative)"
for n in $A $B; do record "dns.${n%%.*}" "$wan" "$(dig +short @ns1.desec.io "$n" A | tail -1)"; done

c0_wan=$(counter wan_to_dmz); c0_a=$(counter dmz_to_tenant_a); c0_b=$(counter dmz_to_tenant_b)

echo "==> 2. C3 passthrough (tenant A) and C2 termination (tenant B)"
leaf_a=$(on tenant-a-app-01 "openssl x509 -in /etc/pki/tls/certs/cloud-ref-ingress-app-a.crt -outform DER | sha256sum | cut -c1-64")
leaf_b=$(on dmz-proxy-a "openssl x509 -in /etc/pki/tls/certs/cloud-ref-ingress-app-b.crt -outform DER | sha256sum | cut -c1-64")
record a.served_leaf_is_tenant_cert "$leaf_a" "$(tls "$wan" "$A")"
record b.served_leaf_is_proxy_cert "$leaf_b" "$(tls "$wan" "$B")"
pub_a=$(on tenant-a-app-01 "openssl pkey -in /etc/pki/tls/private/cloud-ref-ingress-app-a.key -pubout | base64 -w0")
record a.key_only_root_on_tenant "600 root" "$(on tenant-a-app-01 'stat -c "%a %U" /etc/pki/tls/private/cloud-ref-ingress-app-a.key')"
record a.no_matching_key_on_proxy 0 "$(on dmz-proxy-a "w=\$(echo $pub_a | base64 -d); n=0; for f in \$(grep -rlsI -- 'PRIVATE KEY' /etc /root /var/lib/haproxy /home 2>/dev/null); do [ \"\$(openssl pkey -in \$f -pubout 2>/dev/null)\" = \"\$w\" ] && n=\$((n+1)); done; echo \$n")"
record proxy.ingress_keys "cloud-ref-ingress-app-b.key" "$(on dmz-proxy-a 'cd /etc/pki/tls/private && ls cloud-ref-ingress-*.key | tr "\n" " " | sed "s/ $//"')"
for t in a b; do
  n=$A; [ $t = b ] && n=$B
  body=$(curl -sS -m 15 -D "evidence/.ingress-h-$t" "https://$n/drill-$stamp-$t" 2>&1)
  record "$t.chain_valid_and_routed" "tenant-$t-app-01" "$(printf '%s' "$body" | cut -d: -f1 | cut -d. -f1)"
  record "$t.hsts" yes "$(grep -qi '^strict-transport-security: max-age=31536000' "evidence/.ingress-h-$t" && echo yes || echo no)"
  rm -f "evidence/.ingress-h-$t"
  if [ -n "${OPERATOR_PUBLIC_IP:-}" ]; then
    record "$t.client_address_reaches_tenant" "$OPERATOR_PUBLIC_IP" "$(on "tenant-$t-app-01" "grep -F 'drill-$stamp-$t' /var/log/nginx/access.log | tail -1 | cut -d' ' -f1")"
  fi
done

echo "==> 3. Nothing else answers"
record sni.unknown_gets_no_cert closed "$(tls "$wan" "nope-$stamp.$D")"
record sni.missing_gets_no_cert closed "$(tls "$wan" -)"
record plain_http_on_443 closed "$(curl -s -m 8 -o /dev/null -w '%{http_code}' "http://$wan:443/" | grep -q '^[1-5]' && echo answered || echo closed)"
for p in 80 22 8443 8006; do record "wan.tcp_$p" closed "$(tcp_open "$wan" $p)"; done
burst=$(python3 -I - "$wan" "$B" <<'PY'
import socket, ssl, sys
ip, sni = sys.argv[1], sys.argv[2]
c = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT); c.check_hostname = False; c.verify_mode = ssl.CERT_NONE
ok = cut = 0
for i in range(70):
    try:
        with socket.create_connection((ip, 443), timeout=5) as s, c.wrap_socket(s, server_hostname=sni):
            ok += 1
    except Exception:
        cut += 1
print(ok, cut)
PY
)
echo "    burst of 70 handshakes: ${burst% *} completed, ${burst#* } cut"
record rate_limit.burst_cut yes "$([ "${burst#* }" -gt 0 ] && [ "${burst% *}" -ge 40 ] && echo yes || echo "no ($burst)")"
sleep 15
record rate_limit.recovers "$leaf_b" "$(tls "$wan" "$B")"

echo "==> 4. The DMZ is a dead end"
w0=$(counter vlan102_to_wan)
record proxy.no_wan closed "$(inside dmz-proxy-a 1.1.1.1 443)"
# Hypervisor layer: the proxy's output policy drops it before edge-gw-a (counter unchanged);
# gateway layer: the VLAN's counted WAN drop is loaded (no firewall-less probe on VLAN 102).
record proxy.wan_stopped_before_gateway "$w0" "$(counter vlan102_to_wan)"
record gateway.vlan102_wan_drop_rule yes "$(on edge-gw-a 'nft list chain inet msp-edge forward' | grep -q 'iifname "eth1.102" oifname "eth0" counter name "vlan102_to_wan" drop' && echo yes || echo no)"
for x in 10.90.110.21:22 10.90.120.21:22 10.90.102.1:22 10.90.101.12:22 10.90.101.10:43171 10.90.101.10:43172 10.90.101.11:22; do
  record "proxy.to_${x}" closed "$(inside dmz-proxy-a "${x%:*}" "${x#*:}")"
done
record tenant_b.to_tenant_a_ingress closed "$(inside tenant-b-app-01 10.90.110.21 8443)"
record tenant_a.to_tenant_b_ingress closed "$(inside tenant-a-app-01 10.90.120.21 8008)"
record tenant_a.to_proxy closed "$(inside tenant-a-app-01 10.90.102.10 443)"
record tenant_b.to_proxy closed "$(inside tenant-b-app-01 10.90.102.10 443)"

echo "==> 5. Counters and certificate lifetime"
record counter.wan_to_dmz_rose yes "$([ "$(counter wan_to_dmz)" -gt "$c0_wan" ] && echo yes || echo no)"
record counter.dmz_to_tenant_a_rose yes "$([ "$(counter dmz_to_tenant_a)" -gt "$c0_a" ] && echo yes || echo no)"
record counter.dmz_to_tenant_b_rose yes "$([ "$(counter dmz_to_tenant_b)" -gt "$c0_b" ] && echo yes || echo no)"
for n in a b; do
  h=$A; [ $n = b ] && h=$B
  e=$(echo | openssl s_client -connect "$wan:443" -servername "$h" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
  dl=$( [ -n "$e" ] && echo $(( ( $(date -j -f '%b %e %T %Y %Z' "$e" +%s) - $(date +%s) ) / 86400 )) || echo -1)
  echo "    app-$n: $dl days left"
  record "cert.app_$n.over_21_days" yes "$([ "$dl" -gt 21 ] && echo yes || echo "no ($dl)")"
done

printf '{"test":"ingress","timestamp":"%s","checks":[%s],"pass":%s}\n' "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"; exit 1
