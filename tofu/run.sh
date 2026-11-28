#!/usr/bin/env bash
# run.sh: run OpenTofu for this repo with secrets and site names supplied at run time.
#
#   tofu/run.sh init-passphrase     generate the state passphrase into the Keychain (once)
#   tofu/run.sh init                tofu init
#   tofu/run.sh plan -out=spike.tfplan
#   tofu/run.sh <any tofu command>
#
# From .env:      SITE_A_NODE, SITE_A_VM_STORAGE (NG-04: not in Git)
# From Keychain:  cloud-ref-pve   site-a/tofu-tenant@pve!cloud-ref, site-a/tofu-platform@pve!cloud-ref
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

TF_VAR_state_passphrase=$(kc cloud-ref-tofu state-passphrase || true)
need "Keychain cloud-ref-tofu/state-passphrase (run: tofu/run.sh init-passphrase)" "$TF_VAR_state_passphrase"
s=$(kc cloud-ref-pve 'site-a/tofu-tenant@pve!cloud-ref' || true)
need "Keychain site-a tenant token (lab/workstation/fetch-tokens.sh site-a)" "$s"
TF_VAR_site_a_tenant_token="tofu-tenant@pve!cloud-ref=$s"
s=$(kc cloud-ref-pve 'site-a/tofu-platform@pve!cloud-ref' || true)
need "Keychain site-a platform token (lab/workstation/fetch-tokens.sh site-a)" "$s"
TF_VAR_site_a_platform_token="tofu-platform@pve!cloud-ref=$s"
s=""
if [ -n "$missing" ]; then
  echo "missing:$missing" >&2
  exit 1
fi

TF_VAR_site_a_node=$SITE_A_NODE
TF_VAR_site_a_vm_storage=$SITE_A_VM_STORAGE
export TF_VAR_state_passphrase TF_VAR_site_a_tenant_token TF_VAR_site_a_platform_token \
  TF_VAR_site_a_node TF_VAR_site_a_vm_storage

exec tofu -chdir="$here" "$@"
