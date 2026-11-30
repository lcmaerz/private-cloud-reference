#!/usr/bin/env bash
# run.sh: run OpenTofu for this repo with secrets and site names supplied at run time.
#
#   tofu/run.sh init-passphrase     generate the state passphrase into the Keychain (once)
#   tofu/run.sh init                tofu init
#   tofu/run.sh plan -out=spike.tfplan
#   tofu/run.sh up [plan flags]     two-phase, fail-closed first boot (E-02): the resources the
#                                   final plan would create (or replace) are applied first with
#                                   power_on=false (VMs stopped, firewalls created), then
#                                   everything with power_on=true. Running VMs are not touched
#                                   by phase 1. Phase 2 asks for approval as usual.
#                                   --dry-run: show what each phase would do, apply nothing.
#   tofu/run.sh <any tofu command>
#
# From .env:      SITE_A_NODE, SITE_A_VM_STORAGE, SITE_A_EDGE_WAN_ADDR, SITE_A_EDGE_WAN_GW,
#                 OPERATOR_PUBLIC_IP, SITE_B_NODE, SITE_B_VM_STORAGE, SITE_B_EDGE_WAN_ADDR,
#                 SITE_B_EDGE_WAN_GW, SITE_B_WG_ENDPOINT (its address), OPERATOR_LAN_IP,
#                 SITE_A_WG0_PORT / SITE_B_WG0_PORT (default 51820)
#                 (NG-04: not in Git)
#                 VM_SSH_PUBKEY_FILE (default ~/.ssh/cloud-ref_ed25519.pub)
# From Keychain:  cloud-ref-pve   site-a/tofu-tenant@pve!cloud-ref, site-a/tofu-tenant-b@pve!cloud-ref, site-a/tofu-platform@pve!cloud-ref
#                 cloud-ref-tofu  state-passphrase
# Secrets reach tofu as TF_VAR_* environment variables of this process only; they are
# never printed or written to disk. Losing the passphrase means losing the state: keep an
# offline copy (security find-generic-password -s cloud-ref-tofu -a state-passphrase -w).
# Written for bash 3.2 (stock macOS).
set -eu

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/.." && pwd)

kc() { security find-generic-password -s "$1" -a "$2" -w 2>/dev/null; }

if [ "${1:-}" = "init-passphrase" ]; then
  if kc cloud-ref-tofu state-passphrase >/dev/null; then
    echo "state passphrase already in the Keychain (cloud-ref-tofu / state-passphrase); not replaced" >&2
    exit 1
  fi
  # Generated and stored in one step through security -i on stdin: never in argv or on screen.
  python3 -I -c '
import secrets, subprocess
p = secrets.token_urlsafe(48)
cmd = "add-generic-password -s cloud-ref-tofu -a state-passphrase -l \"cloud-ref OpenTofu state passphrase\" -w \"%s\"\n" % p
subprocess.run(["security", "-i"], input=cmd, capture_output=True, text=True, check=True)'
  kc cloud-ref-tofu state-passphrase >/dev/null && echo "stored a new state passphrase in the Keychain (cloud-ref-tofu / state-passphrase)"
  echo "Keep an offline copy: without it the encrypted state cannot be read."
  exit 0
fi

command -v tofu >/dev/null 2>&1 || { echo "tofu not found (brew install opentofu)" >&2; exit 1; }
[ -f "$repo/.env" ] || { echo "missing $repo/.env" >&2; exit 1; }
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a

missing=""
need() { # name value
  [ -n "$2" ] || missing="$missing $1"
}
need SITE_A_NODE "${SITE_A_NODE:-}"
need SITE_A_VM_STORAGE "${SITE_A_VM_STORAGE:-}"
need SITE_B_NODE "${SITE_B_NODE:-}"
need SITE_B_VM_STORAGE "${SITE_B_VM_STORAGE:-}"

TF_VAR_state_passphrase=$(kc cloud-ref-tofu state-passphrase || true)
need "Keychain cloud-ref-tofu/state-passphrase (run: tofu/run.sh init-passphrase)" "$TF_VAR_state_passphrase"
s=$(kc cloud-ref-pve 'site-a/tofu-tenant@pve!cloud-ref' || true)
need "Keychain site-a tenant token (lab/workstation/fetch-tokens.sh site-a)" "$s"
TF_VAR_site_a_tenant_token="tofu-tenant@pve!cloud-ref=$s"
s=$(kc cloud-ref-pve 'site-a/tofu-tenant-b@pve!cloud-ref' || true)
need "Keychain site-a tenant B token (lab/workstation/fetch-tokens.sh site-a)" "$s"
TF_VAR_site_a_tenant_b_token="tofu-tenant-b@pve!cloud-ref=$s"
s=$(kc cloud-ref-pve 'site-a/tofu-platform@pve!cloud-ref' || true)
need "Keychain site-a platform token (lab/workstation/fetch-tokens.sh site-a)" "$s"
TF_VAR_site_a_platform_token="tofu-platform@pve!cloud-ref=$s"
s=$(kc cloud-ref-pve 'site-b/tofu-tenant@pve!cloud-ref' || true)
need "Keychain site-b tenant token (lab/workstation/fetch-tokens.sh site-b)" "$s"
TF_VAR_site_b_tenant_token="tofu-tenant@pve!cloud-ref=$s"
s=$(kc cloud-ref-pve 'site-b/tofu-platform@pve!cloud-ref' || true)
need "Keychain site-b platform token (lab/workstation/fetch-tokens.sh site-b)" "$s"
TF_VAR_site_b_platform_token="tofu-platform@pve!cloud-ref=$s"
s=""
if [ -n "$missing" ]; then
  echo "missing:$missing" >&2
  exit 1
fi

pubkey_file=${VM_SSH_PUBKEY_FILE:-$HOME/.ssh/cloud-ref_ed25519.pub}
case "${1:-}" in
  init|validate|fmt|providers|version) TF_VAR_vm_ssh_public_key=${TF_VAR_vm_ssh_public_key:-ssh-ed25519 AAAA-placeholder} ;;
  *)
    if [ -f "$pubkey_file" ]; then
      TF_VAR_vm_ssh_public_key=$(cat "$pubkey_file")
    else
      echo "missing VM SSH public key $pubkey_file (ssh-keygen -t ed25519 -f ${pubkey_file%.pub})" >&2
      exit 1
    fi ;;
esac
export TF_VAR_vm_ssh_public_key

TF_VAR_site_a_node=$SITE_A_NODE
TF_VAR_site_a_vm_storage=$SITE_A_VM_STORAGE
TF_VAR_site_a_edge_wan_address=${SITE_A_EDGE_WAN_ADDR:-}
TF_VAR_site_a_edge_wan_gateway=${SITE_A_EDGE_WAN_GW:-}
TF_VAR_site_a_edge_wan_mac=${SITE_A_EDGE_WAN_MAC:-}
TF_VAR_operator_public_ip=${OPERATOR_PUBLIC_IP:-}
TF_VAR_site_b_node=$SITE_B_NODE
TF_VAR_site_b_vm_storage=$SITE_B_VM_STORAGE
TF_VAR_site_b_edge_wan_address=${SITE_B_EDGE_WAN_ADDR:-}
TF_VAR_site_b_edge_wan_gateway=${SITE_B_EDGE_WAN_GW:-}
TF_VAR_site_b_public_ip=$(printf '%s' "${SITE_B_WG_ENDPOINT:-}" | cut -d: -f1)
TF_VAR_operator_lan_ip=${OPERATOR_LAN_IP:-}
TF_VAR_site_a_wg0_port=${SITE_A_WG0_PORT:-51820}
TF_VAR_site_b_wg0_port=${SITE_B_WG0_PORT:-51820}
TF_VAR_ntfy_public_ip=${NTFY_PUBLIC_IP:-}
case "${SITE_A_INGRESS_OPEN:-0}" in 1|true) TF_VAR_site_a_ingress_open=true ;; *) TF_VAR_site_a_ingress_open=false ;; esac
case "${SITE_B_INGRESS_OPEN:-0}" in 1|true) TF_VAR_site_b_ingress_open=true ;; *) TF_VAR_site_b_ingress_open=false ;; esac
export TF_VAR_state_passphrase TF_VAR_site_a_tenant_token TF_VAR_site_a_tenant_b_token TF_VAR_site_a_platform_token \
  TF_VAR_site_a_node TF_VAR_site_a_vm_storage TF_VAR_site_a_edge_wan_address \
  TF_VAR_site_a_edge_wan_gateway TF_VAR_site_a_edge_wan_mac TF_VAR_operator_public_ip \
  TF_VAR_site_b_tenant_token TF_VAR_site_b_platform_token TF_VAR_site_b_node \
  TF_VAR_site_b_vm_storage TF_VAR_site_b_edge_wan_address TF_VAR_site_b_edge_wan_gateway \
  TF_VAR_site_b_public_ip TF_VAR_operator_lan_ip TF_VAR_site_a_wg0_port TF_VAR_site_b_wg0_port \
  TF_VAR_ntfy_public_ip TF_VAR_site_a_ingress_open TF_VAR_site_b_ingress_open

if [ "${1:-}" = "up" ]; then
  shift
  # Flags go to all three steps; -auto-approve only to the two applies (plan rejects it);
  # -replace=<addr> only to the plan and phase 1 (V-07): phase 2 would replace it a second time.
  approve=""; dry=0; flags=(); repl=()
  for f in "$@"; do
    case "$f" in
      -auto-approve) approve="-auto-approve" ;;
      --dry-run) dry=1 ;;
      -replace=*) repl+=("$f") ;;
      *) flags+=("$f") ;;
    esac
  done
  # Phase 1 covers only what the final plan creates or replaces: those VMs come up stopped
  # with their hypervisor firewalls in place (E-02). A plain power_on=false apply would also
  # stop every VM that is already running.
  plan="$here/.up.tfplan"
  trap 'rm -f "$plan"' EXIT
  tofu -chdir="$here" plan -input=false -var power_on=true -out="$plan" ${flags[@]+"${flags[@]}"} ${repl[@]+"${repl[@]}"} >/dev/null
  targets=$(tofu -chdir="$here" show -json "$plan" | python3 -I -c '
import json, sys
p = json.load(sys.stdin)
for rc in p.get("resource_changes", []):
    if "create" in rc["change"]["actions"]:
        print(rc["address"])')
  rm -f "$plan"
  if [ "$dry" = 1 ]; then
    if [ -n "$targets" ]; then
      echo "phase 1 would create, VMs stopped (power_on=false):"; printf '  %s\n' $targets
    else
      echo "phase 1 would be skipped: nothing new to create"
    fi
    echo "phase 2 would apply everything with power_on=true"
    exit 0
  fi
  if [ -n "$targets" ]; then
    echo "==> phase 1: new resources only, VMs stopped, firewalls applied (power_on=false):"
    t_args=()
    for t in $targets; do echo "      $t"; t_args+=("-target=$t"); done
    tofu -chdir="$here" apply -input=false $approve -var power_on=false ${flags[@]+"${flags[@]}"} ${repl[@]+"${repl[@]}"} "${t_args[@]}"
  else
    echo "==> phase 1: nothing new to create; skipped"
  fi
  echo "==> phase 2: start VMs (power_on=true)"
  exec tofu -chdir="$here" apply -input=false $approve -var power_on=true ${flags[@]+"${flags[@]}"}
fi

exec tofu -chdir="$here" "$@"
