#!/usr/bin/env bash
# tofu-state-check.sh: V-06 (state half) - OpenTofu state and plan are ciphertext at rest.
#
#   lab/verify/tofu-state-check.sh [plan-file]     (plan file relative to tofu/, optional)
#
# Checks tofu/terraform.tfstate is an OpenTofu encrypted envelope with no plaintext
# resources, that none of the kit's secrets appear in it (compared in memory, never
# printed), that the plan file is not a readable plan archive, and that tofu refuses the
# state without the passphrase (enforced = true).
# Writes evidence/tofu-state-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
state="$repo/tofu/terraform.tfstate"
plan=${1:+$repo/tofu/$1}

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$repo/evidence"
out="$repo/evidence/tofu-state-$stamp.json"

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
kc() { security find-generic-password -s "$1" -a "$2" -w 2>/dev/null; }

echo "==> OpenTofu state/plan encryption check"
if [ -f "$state" ]; then
  record state.envelope encrypted "$(python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
print("encrypted" if "encrypted_data" in d and "resources" not in d else "plaintext")' "$state" 2>/dev/null || echo unreadable)"
  # Secrets from the Keychain, compared without printing; a hit names only the secret.
  hits=$(python3 -I -c '
import subprocess, sys
raw = open(sys.argv[1], "rb").read()
items = [("cloud-ref-tofu", "state-passphrase")] + [
    ("cloud-ref-pve", "site-a/%s@pve!cloud-ref" % u) for u in ("tofu-tenant", "tofu-tenant-b", "tofu-platform", "tofu-probe")]
hits = []
for svc, acct in items:
    r = subprocess.run(["security", "find-generic-password", "-s", svc, "-a", acct, "-w"], capture_output=True, text=True)
    v = r.stdout.strip()
    if v and v.encode() in raw:
        hits.append(acct)
print(",".join(hits) if hits else "none")' "$state")
  record state.no_secrets none "$hits"
  pp=$(kc cloud-ref-tofu state-passphrase || true)
  if [ -n "$pp" ]; then
    wrong=$(cd "$repo/tofu" && TF_VAR_state_passphrase="wrong-passphrase-wrong-passphrase-xx" \
      TF_VAR_site_a_tenant_token=x TF_VAR_site_a_platform_token=x TF_VAR_site_a_node=x TF_VAR_site_a_vm_storage=x \
      tofu state list >/dev/null 2>&1 && echo readable || echo refused)
    record state.wrong_passphrase refused "$wrong"
  fi
  pp=""
else
  record state.exists yes no
fi
if [ -n "$plan" ]; then
  if [ -f "$plan" ]; then
    magic=$(head -c 2 "$plan" | od -An -c | tr -d ' ')
    record plan.not_plain_archive yes "$([ "$magic" = "PK" ] && echo no || echo yes)"
  else
    record plan.exists yes no
  fi
fi

printf '{"test":"tofu-state-encryption","timestamp":"%s","checks":[%s],"pass":%s}\n' "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
