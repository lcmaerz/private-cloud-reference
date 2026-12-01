#!/usr/bin/env bash
# promote.sh: four-eyes promotion of a mirror snapshot to prod (card siteb-mirror).
#
#   lab/workstation/promote.sh --init                 create the two approver keys + signers file
#   lab/workstation/promote.sh <staging|YYYY-MM-DD>   request, two signatures, promote, push
#
# A promotion request names the snapshot and the manifest hash of its signed repository metadata
# (computed on repo-sync-a by cloud-ref-promotion-verify). Two approvers sign it with their own
# SSH keys (ssh-keygen -Y sign, namespace cloud-ref-promotion). repo-sync-a promotes only with
# two valid signatures from different approvers, and repo-serve-a accepts a pushed tree only if
# its prod snapshot carries such an approval matching its content: a compromised repo-sync-a
# alone cannot promote.
# Lab: both approver keys live on this workstation (~/.ssh/cloud-ref-approver-{1,2}); in
# production each approver signs on their own device and only the signature file travels.
# The allowed-signers file (public keys) is lab/workstation/repo/promotion-signers (gitignored).
# Bash 3.2.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
signers=lab/workstation/repo/promotion-signers
ns=cloud-ref-promotion

if [ "${1:-}" = --init ]; then
  for i in 1 2; do
    k="$HOME/.ssh/cloud-ref-approver-$i"
    [ -s "$k" ] || { ssh-keygen -q -t ed25519 -N '' -C "cloud-ref promotion approver-$i" -f "$k"; echo "created $k"; }
  done
  mkdir -p "$(dirname "$signers")"
  { for i in 1 2; do printf 'approver-%s namespaces="%s" %s\n' "$i" "$ns" "$(cut -d' ' -f1,2 "$HOME/.ssh/cloud-ref-approver-$i.pub")"; done; } > "$signers"
  echo "==> $signers (deploy with: ansible-playbook playbooks/repo.yml)"
  exit 0
fi

tgt=${1:?usage: $0 --init | <staging|YYYY-MM-DD>}
[ -s "$signers" ] || { echo "run $0 --init first" >&2; exit 1; }
on() { ansible repo-sync-a -b -m ansible.builtin.shell -a "$1" -o 2>/dev/null | sed -n 's/^[^|]* | [A-Z]* | rc=0 | (stdout) //p'; }
if [ "$tgt" = staging ]; then tgt=$(on "basename \$(readlink /srv/repo/staging)"); fi
case "$tgt" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;; *) echo "no snapshot date ($tgt)" >&2; exit 1 ;; esac
m=$(on "/usr/local/sbin/cloud-ref-promotion-verify --manifest /srv/repo/snapshots/$tgt")
case "$m" in [0-9a-f]*) [ ${#m} = 64 ] || { echo "no manifest for $tgt" >&2; exit 1; } ;; *) echo "no manifest for $tgt" >&2; exit 1 ;; esac

dir="$repo/lab/workstation/repo/promotions/$tgt"
mkdir -p "$dir"; rm -f "$dir"/PROMOTION*
printf 'cloud-ref promotion v1\nsnapshot: %s\nmanifest-sha256: %s\nrequested: %s\n' "$tgt" "$m" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$dir/PROMOTION"
echo "==> request for $tgt (manifest ${m:0:16}...)"
for i in 1 2; do
  ssh-keygen -Y sign -q -f "$HOME/.ssh/cloud-ref-approver-$i" -n "$ns" "$dir/PROMOTION" >/dev/null
  mv "$dir/PROMOTION.sig" "$dir/PROMOTION.approver-$i.sig"
  ssh-keygen -Y verify -f "$signers" -I "approver-$i" -n "$ns" -s "$dir/PROMOTION.approver-$i.sig" < "$dir/PROMOTION" >/dev/null
  echo "    signed by approver-$i"
done
ansible-playbook playbooks/repo.yml -e promote="$tgt" -e promotion_dir="$dir" | grep -E 'prod ->|approved|FAILED|fatal|RECAP' -A0 || true
