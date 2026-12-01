#!/usr/bin/env bash
# v07-check.sh: V-07, rebuild edge-gw-a from nothing (card v07-edge-rebuild).
#
#   lab/verify/v07-check.sh               dry run: preflight + the planned replacement, nothing changes
#   lab/verify/v07-check.sh --run         the real drill (asks for a typed confirmation)
#   lab/verify/v07-check.sh --run --from N  resume at step N after a stop (steps are idempotent)
#
# Assumes edge-gw-a is compromised: its keys and certificates must not be trusted afterwards.
#  1. revoke edge-gw-a's ca-a certificates (host, alloy) by serial;
#  2. replace the VM and its WAN firewall (tofu/run.sh up: the VM comes up stopped with the
#     firewall in place, E-02), with the temporary Day-0 SSH rule (edge_day0_ssh);
#  3. Day-0 over the WAN address from OPERATOR_PUBLIC_IP: new wg0 key generated on the gateway;
#  4. re-key the peers: edge-gw-b (stale peer removed), pve-site-a's wg-metrics, and the
#     operator's tunnel (manual: the macOS app; the drill waits and times it);
#  5. close Day-0 in both layers (edge-day0.sh --close, Tofu without edge_day0_ssh);
#  6. converge: edge-gw.yml, pki.yml (re-enrol), repo.yml, obs.yml, the startup stage;
#  7. checks: edge-day0, edge-nft, V-01/V-02 isolation, ingress, inter-site metrics delivery, the
#     old wg0 key gone from every peer, the old serials refused as revoked; RTO = step 1 to the
#     end of the isolation drill.
# While it runs Site A has no gateway: tenants, mirror, receivers, inter-site and public ingress
# on Site A are down, and the dead-man checks page (detection working). Location: the operator's
# public IP must be OPERATOR_PUBLIC_IP (the Day-0 rule admits only that source).
# Writes evidence/v07-<timestamp>.json (local, gitignored). Bash 3.2.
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
out="evidence/v07-$stamp.json"
state="evidence/.v07-state"   # old key and serials survive a --from resume
log="evidence/.v07-$stamp.log"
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
hosta() { local s="sudo -n "; [ "${SITE_A_SSH%@*}" = root ] && s=""; ssh -o BatchMode=yes "$SITE_A_SSH" "${s}bash -s" 2>&1; }
finish() {
  printf '{"test":"v07","mode":"%s","timestamp":"%s","notes":"%s","checks":[%s],"pass":%s}\n' "$mode" "$ts" "$(json_escape "${notes# }")" "$checks" "$all_pass" > "$out"
  echo "    evidence: $repo/$out"
  if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
  echo "==> FAIL"; exit 1
}
stop() { # step message: abort with how to resume (the time until the resume is not RTO)
  date +%s > "$state.stopped"
  echo "==> STOPPED in step $1: $2" >&2
  echo "    log: $repo/$log; fix the cause, then: $0 --run --from $1" >&2
  record "step_$1.completed" yes no; finish
}
run_step() { # n description command... (output to the log)
  echo "    [$1] $2"
  { echo "=== step $1: $2"; shift 2; "$@"; } >>"$log" 2>&1
}

mode=dry-run; from=1
[ "${1:-}" = --run ] && mode=run
[ "${2:-}" = --from ] && from=${3:?--from N}
wan=${SITE_A_EDGE_WAN_ADDR%/*}
REPL="-replace=proxmox_virtual_environment_vm.edge_gw_a -replace=module.edge_gw_a_wan_firewall.terraform_data.instance"

echo "==> Preflight"
if [ "$from" = 1 ]; then
  record pre.wg0_reaches_edge_gw_a pong "$(ansible edge-gw-a -m ping -o 2>/dev/null | grep -o pong | head -1)"
  me=$(dig +short myip.opendns.com @resolver1.opendns.com 2>/dev/null | tail -1)
  record pre.at_operator_public_ip yes "$([ -n "$me" ] && [ "$me" = "${OPERATOR_PUBLIC_IP:-}" ] && echo yes || echo no)"
  record pre.wan_mac_pinned "${SITE_A_EDGE_WAN_MAC:-unset}" "$(hosta <<'EOF' | sed -n 's/^net0: virtio=\([0-9A-F:]*\),.*/\1/p'
qm config 8101
EOF
)"
  oldkey=$(on edge-gw-a 'cat /etc/wireguard/wg0.pub')
  record pre.wg0_key_handed_over "$oldkey" "$(cat lab/workstation/keys/edge-gw-a.wg0.pub 2>/dev/null)"
  serials=$(on edge-gw-a 'for c in /etc/cloud-ref/tls/*.crt; do step-cli certificate inspect "$c" --format json 2>/dev/null | python3 -c "import json,sys; print(json.load(sys.stdin)[\"serial_number\"])"; done | sort -u | tr "\n" " "')
  record pre.certificate_serials_found yes "$([ "$(echo $serials | wc -w | tr -d ' ')" -ge 2 ] && echo yes || echo "no ($serials)")"
  record pre.ca_a_healthy ok "$(on ca-a 'step-cli ca health --ca-url https://10.90.101.12 --root /etc/step-ca/certs/root_ca.crt 2>&1')"
  plan=$(tofu/run.sh up --dry-run $REPL -var edge_day0_ssh=true 2>&1 | grep '^  ' | sed 's/^ *//' | sort | tr '\n' ' ')
  record pre.plan_replaces_vm_and_firewall "module.edge_gw_a_wan_firewall.proxmox_virtual_environment_firewall_ipset.ipfilter module.edge_gw_a_wan_firewall.proxmox_virtual_environment_firewall_options.this module.edge_gw_a_wan_firewall.proxmox_virtual_environment_firewall_rules.allow module.edge_gw_a_wan_firewall.terraform_data.instance proxmox_virtual_environment_vm.edge_gw_a " "$plan"
  lab/verify/edge-nft-check.sh site-a >/dev/null 2>&1; record pre.edge_nft_baseline 0 "$?"
  h=$(date +%H%M | sed "s/^0*//"); h=${h:-0}
  if { [ "$h" -ge 215 ] && [ "$h" -le 315 ]; } || { [ "$h" -ge 415 ] && [ "$h" -le 630 ]; }; then note "WARNING: close to the 02:30 backups or the evidence runs (04:30, Sunday 05:30)"; fi
  printf 'oldkey=%s\nserials=%s\n' "$oldkey" "$serials" > "$state"
fi
oldkey=$(sed -n 's/^oldkey=//p' "$state" 2>/dev/null); serials=$(sed -n 's/^serials=//p' "$state" 2>/dev/null)

if [ "$mode" = dry-run ]; then
  echo "==> Dry run: the drill would"
  echo "    1 revoke serials: $serials"
  echo "    2 tofu/run.sh up -auto-approve $REPL -var edge_day0_ssh=true"
  echo "    3 edge-day0.sh site-a over $wan from OPERATOR_PUBLIC_IP (new wg0 key)"
  echo "    4 bootstrap-edge.yml -l edge-gw-b, push-stage.sh site-a host-metrics, render-wg-oob.sh + your tunnel edit"
  echo "    5 edge-day0.sh site-a --close, tofu/run.sh apply -var power_on=true"
  echo "    6 edge-gw.yml, pki.yml, repo.yml, obs.yml -l edge-gw-a, push-stage.sh site-a startup"
  echo "    7 checks; Site A down meanwhile, dead-man pages expected"
  rm -f "$state"; finish
fi

[ "$all_pass" = true ] || { echo "==> preflight failed: nothing changed"; finish; }
if [ "$from" = 1 ]; then
  printf 'Rebuild edge-gw-a now? Site A goes down. Type "rebuild edge-gw-a": '
  read -r answer </dev/tty
  [ "$answer" = "rebuild edge-gw-a" ] || { echo "not confirmed: nothing changed"; rm -f "$state"; exit 1; }
  date +%s > "$state.t0"
fi
t0=$(cat "$state.t0")
# Time spent stopped between runs is left out of the RTO.
if [ -s "$state.stopped" ]; then
  echo $(( $(cat "$state.paused" 2>/dev/null || echo 0) + $(date +%s) - $(cat "$state.stopped") )) > "$state.paused"
  rm -f "$state.stopped"
fi

if [ "$from" -le 1 ]; then
  echo "==> 1. Revoke edge-gw-a's certificates on ca-a"
  for s in $serials; do
    r=$(on ca-a "o='--ca-url https://10.90.101.12 --root /etc/step-ca/certs/root_ca.crt'; t=\$(step-cli ca token $s --revoke --provisioner cloud-ref-ansible --provisioner-password-file /etc/step-ca/secrets/provisioner-password \$o --not-after 5m) && step-cli ca revoke $s --token \"\$t\" --reason 'V-07: edge-gw-a rebuilt (assumed compromised)' \$o 2>&1")
    printf '%s\n' "$r" | grep -qiE 'revoked' || stop 1 "revoke $s: $(printf '%s' "$r" | tr '\n' ' ')"
  done
fi
if [ "$from" -le 2 ]; then
  echo "==> 2. Replace the VM and its WAN firewall (Day-0 SSH rule on)"
  # shellcheck disable=SC2086
  run_step 2 "tofu up with replace" tofu/run.sh up -auto-approve $REPL -var edge_day0_ssh=true || stop 2 "tofu"
  note "VM replaced after $(( $(date +%s) - t0 )) s"
fi
if [ "$from" -le 3 ]; then
  echo "==> 3. Day-0 over the WAN address (new wg0 key)"
  ssh-keygen -R "$wan" >/dev/null 2>&1; ssh-keygen -R 10.90.254.1 >/dev/null 2>&1
  i=0; until ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -i "$HOME/.ssh/cloud-ref_ed25519" "ops@$wan" 'cloud-init status --wait >/dev/null 2>&1; true' >/dev/null 2>&1; do
    i=$((i + 1)); [ $i -ge 60 ] && stop 3 "no SSH on $wan:22 after 5 min"; sleep 5
  done
  run_step 3 "edge-day0.sh site-a" lab/edge-day0.sh site-a || stop 3 "edge-day0.sh"
  [ "$(cat lab/workstation/keys/edge-gw-a.wg0.pub)" != "$oldkey" ] || stop 3 "wg0 key unchanged"
  note "new wg0 key after $(( $(date +%s) - t0 )) s"
fi
if [ "$from" -le 4 ]; then
  echo "==> 4. Re-key the peers"
  run_step 4 "bootstrap-edge.yml -l edge-gw-b" ansible-playbook playbooks/bootstrap-edge.yml -l edge-gw-b || stop 4 "edge-gw-b"
  run_step 4 "host-metrics site-a" lab/push-stage.sh site-a host-metrics || stop 4 "host-metrics"
  run_step 4 "render-wg-oob.sh" lab/workstation/render-wg-oob.sh || stop 4 "render-wg-oob.sh"
  tw=$(date +%s)
  echo "    MANUAL: in the WireGuard app, edit the tunnel's edge-gw-a peer (10.90.254.1):"
  echo "            PublicKey = $(cat lab/workstation/keys/edge-gw-a.wg0.pub)"
  echo "            (full peer block in lab/workstation/wg-oob.conf), save, reactivate."
  printf '    press Enter when done: '; read -r _ </dev/tty
  # SSH over wg0 as Ansible does (bound to 10.90.254.10): the gateway answers no ping from the
  # operator, and macOS would send one from 10.90.253.10 anyway.
  i=0; until ansible edge-gw-a -m ansible.builtin.ping -o >/dev/null 2>&1; do i=$((i + 1)); [ $i -ge 30 ] && stop 4 "edge-gw-a not reachable over wg0 (SSH)"; sleep 2; done
  note "operator tunnel edit: $(( $(date +%s) - tw )) s"
fi
if [ "$from" -le 5 ]; then
  echo "==> 5. Close Day-0 in both layers"
  run_step 5 "edge-day0.sh site-a --close" lab/edge-day0.sh site-a --close || stop 5 "close on the gateway"
  run_step 5 "tofu apply without edge_day0_ssh" tofu/run.sh apply -auto-approve -var power_on=true || stop 5 "close on the hypervisor"
fi
if [ "$from" -le 6 ]; then
  echo "==> 6. Converge"
  run_step 6 "edge-gw.yml" ansible-playbook playbooks/edge-gw.yml -l edge-gw-a || stop 6 "edge-gw.yml"
  run_step 6 "pki.yml" ansible-playbook playbooks/pki.yml || stop 6 "pki.yml"
  run_step 6 "repo.yml" ansible-playbook playbooks/repo.yml || stop 6 "repo.yml"
  run_step 6 "obs.yml" ansible-playbook playbooks/obs.yml -l edge-gw-a || stop 6 "obs.yml"
  run_step 6 "startup site-a" lab/push-stage.sh site-a startup || stop 6 "startup"
fi

echo "==> 7. Checks"
lab/verify/edge-day0-check.sh site-a >>"$log" 2>&1; record check.edge_day0 0 "$?"
lab/verify/edge-nft-check.sh site-a >>"$log" 2>&1; record check.edge_nft 0 "$?"
lab/verify/test-2.sh site-a isolation >>"$log" 2>&1; record check.v01_v02_isolation 0 "$?"
paused=$(cat "$state.paused" 2>/dev/null || echo 0)
rto=$(( $(date +%s) - t0 - paused ))
note "RTO (revocation to isolation drill passed, $paused s stopped left out): $rto s"
lab/verify/ingress-check.sh >>"$log" 2>&1; record check.ingress_site_a 0 "$?"
lab/verify/metrics-check.sh >>"$log" 2>&1; record check.intersite_metrics 0 "$?"
newkey=$(on edge-gw-a 'cat /etc/wireguard/wg0.pub')
record key.new_differs_from_old yes "$([ -n "$newkey" ] && [ "$newkey" != "$oldkey" ] && echo yes || echo no)"
record key.old_gone_from_edge_gw_b 0 "$(on edge-gw-b "wg show wg0 peers | grep -cxF '$oldkey'")"
record key.old_gone_from_pve_site_a 0 "$(hosta <<EOF
wg show wg-metrics peers | grep -cxF '$oldkey'
EOF
)"
for s in $serials; do
  r=$(on ca-a "o='--ca-url https://10.90.101.12 --root /etc/step-ca/certs/root_ca.crt'; t=\$(step-cli ca token $s --revoke --provisioner cloud-ref-ansible --provisioner-password-file /etc/step-ca/secrets/provisioner-password \$o --not-after 5m) && step-cli ca revoke $s --token \"\$t\" \$o 2>&1")
  record "pki.old_serial_${s: -8}_revoked" yes "$(printf '%s' "$r" | grep -qi 'is already revoked' && echo yes || echo "no ($(printf '%s' "$r" | tr '\n' ' ' | cut -c1-120))")"
done
record rto.under_60_min yes "$([ "$rto" -lt 3600 ] && echo yes || echo "no ($rto s)")"
rm -f "$state" "$state.t0" "$state.paused" "$state.stopped"
finish
