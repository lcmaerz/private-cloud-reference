#!/usr/bin/env bash
# pki-root.sh: the offline root CA, on the operator workstation only (card pki-split, S-02).
#
#   lab/workstation/pki-root.sh init                 create the root (once)
#   lab/workstation/pki-root.sh sign <site> <csr> <out-crt>
#                                                    sign a site's intermediate (ca-a / ca-b)
#   lab/workstation/pki-root.sh cert                 print the root certificate's path
#
# The root key never leaves this machine: it lives in $PKI_DIR (outside the repo), encrypted
# with a passphrase that is generated straight into the login Keychain (service cloud-ref-pki,
# account root-passphrase) and reaches `step` on stdin only. It signs nothing but the two
# intermediates. Keep an offline backup of $PKI_DIR and the passphrase (ASM-06).
#
# Intermediates: 1 year, pathlen 0, critical name constraints: DNS msp.internal (and below),
# IP ranges of their own site only, so a compromised ca-a cannot issue for Site B addresses:
#   site-a  10.90.96.0/19 (VLANs 96-127: 101, 102, 110, 120)  10.90.254.1/32 (edge-gw-a wg0)
#   site-b  10.90.192.0/19 (VLANs 192-223: 201, 202, 210, 220) 10.90.254.2/32 (edge-gw-b wg0)
#           10.90.252.0/24 (Site B host plane)
# Bash 3.2.
set -eu

PKI_DIR="${CLOUD_REF_PKI_DIR:-$HOME/Library/Application Support/cloud-ref/pki}"
ROOT_CRT="$PKI_DIR/root_ca.crt"
ROOT_KEY="$PKI_DIR/root_ca.key"
kc() { security find-generic-password -s cloud-ref-pki -a root-passphrase -w 2>/dev/null; }
command -v step >/dev/null 2>&1 || { echo "step not found (brew install step)" >&2; exit 1; }

case "${1:-}" in
  init)
    if [ -e "$ROOT_KEY" ]; then echo "root key already exists in $PKI_DIR; not replaced" >&2; exit 1; fi
    mkdir -p "$PKI_DIR"; chmod 700 "$PKI_DIR"
    if ! kc >/dev/null; then
      python3 -I -c '
import secrets, subprocess
p = secrets.token_urlsafe(32)
subprocess.run(["security", "-i"], input="add-generic-password -s cloud-ref-pki -a root-passphrase -l \"cloud-ref root CA key passphrase\" -w \"%s\"\n" % p,
               capture_output=True, text=True, check=True)'
    fi
    kc | step certificate create "cloud-ref Root CA" "$ROOT_CRT" "$ROOT_KEY" \
      --profile root-ca --kty EC --curve P-256 --not-after 87600h --password-file /dev/stdin >/dev/null
    chmod 600 "$ROOT_KEY"
    echo "root CA created: $ROOT_CRT"
    step certificate inspect "$ROOT_CRT" --short
    echo "fingerprint (sha256): $(step certificate fingerprint "$ROOT_CRT")"
    echo "Back up $PKI_DIR and the Keychain item cloud-ref-pki / root-passphrase offline."
    ;;
  sign)
    site=${2:-}; csr=${3:-}; out=${4:-}
    case "$site" in
      site-a) ips='"10.90.96.0/19", "10.90.254.1/32"'; cn="cloud-ref Intermediate CA A" ;;
      site-b) ips='"10.90.192.0/19", "10.90.254.2/32", "10.90.252.0/24"'; cn="cloud-ref Intermediate CA B" ;;
      *) echo "usage: $0 sign site-a|site-b <csr> <out-crt>" >&2; exit 2 ;;
    esac
    [ -s "$csr" ] && [ -n "$out" ] || { echo "usage: $0 sign site-a|site-b <csr> <out-crt>" >&2; exit 2; }
    [ -s "$ROOT_KEY" ] || { echo "no root key: run $0 init" >&2; exit 1; }
    # The CSR comes from the CA VM: only its public key is used; subject, usages and
    # constraints come from this template, never from the CSR.
    tpl=$(mktemp); trap 'rm -f "$tpl"' EXIT
    cat > "$tpl" <<TPL
{
  "subject": {"commonName": "$cn"},
  "keyUsage": ["certSign", "crlSign"],
  "basicConstraints": {"isCA": true, "maxPathLen": 0},
  "nameConstraints": {
    "critical": true,
    "permittedDNSDomains": ["msp.internal"],
    "permittedIPRanges": [$ips]
  }
}
TPL
    kc | step certificate sign "$csr" "$ROOT_CRT" "$ROOT_KEY" --template "$tpl" \
      --not-after 8760h --password-file /dev/stdin > "$out"
    echo "signed $cn -> $out"
    step certificate inspect "$out" --short
    ;;
  cert) printf '%s\n' "$ROOT_CRT" ;;
  *) echo "usage: $0 init | sign site-a|site-b <csr> <out-crt> | cert" >&2; exit 2 ;;
esac
