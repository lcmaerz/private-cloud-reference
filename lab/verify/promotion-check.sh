#!/usr/bin/env bash
# promotion-check.sh: four-eyes mirror promotion (card siteb-mirror).
#
#   lab/verify/promotion-check.sh
#
# Positive: repo-serve-a's live prod snapshot is approved by two approvers and matches its
# content; ca-b (no egress) is a full mirror client and reads the signed metadata over wg0.
# Negative on repo-sync-a (prod must stay where it is after each): promotion without a request;
# one signature; the same approver twice; a signature by an unknown key; a request whose
# manifest hash does not match the snapshot.
# Negative on repo-serve-a (a compromised repo-sync-a): root points prod at an unapproved
# snapshot and pushes: the tree is refused and the approved one stays live; the link is
# restored (also on interrupt) and pushed again.
# Writes evidence/promotion-<timestamp>.json (local, gitignored). Bash 3.2.
set -u
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/promotion-$stamp.json"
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
on() { # inventory host, script -> stdout (root)
  ansible "$1" -b -m ansible.builtin.shell -a "$2" -o </dev/null 2>/dev/null \
    | sed -n 's/^[^|]* | [A-Z]* | rc=[0-9]* | (stdout) //p' | sed 's/\\n/\n/g' | sed 's/ (stderr) .*//'
}
ns=cloud-ref-promotion
w=$(mktemp -d); trap 'rm -rf "$w"' EXIT
prod=$(on repo-sync-a "basename \$(readlink /srv/repo/prod)")
other=$(on repo-sync-a "ls -1 /srv/repo/snapshots | grep -vx '$prod' | tail -1")
echo "    prod $prod, unapproved test snapshot ${other:-none}"
[ -n "$other" ] || { echo "need a second snapshot for the negative cases" >&2; exit 2; }

echo "==> Positive"
record "serve.live_prod_approved" yes "$(on repo-serve-a "/usr/local/sbin/cloud-ref-promotion-verify /srv/repo/live/\$(readlink /srv/repo/live/prod) >/dev/null && echo yes || echo no")"
record "ca-b.full_mirror_client" "cloud-ref-almalinux cloud-ref-epel cloud-ref-extras cloud-ref-grafana" "$(on ca-b "dnf -q repolist | awk 'NR>1{print \$1}' | sort | tr '\n' ' ' | sed 's/ \$//'")"
record "ca-b.metadata_over_wg0" yes "$(on ca-b "dnf -y -q --refresh makecache >/dev/null 2>&1 && echo yes || echo no")"

echo "==> Negative on repo-sync-a (prod must stay $prod)"
m=$(on repo-sync-a "/usr/local/sbin/cloud-ref-promotion-verify --manifest /srv/repo/snapshots/$other")
req() { printf 'cloud-ref promotion v1\nsnapshot: %s\nmanifest-sha256: %s\nrequested: %s\n' "$other" "$1" "$ts" > "$w/PROMOTION"; }
sign() { # key name
  ssh-keygen -Y sign -q -f "$1" -n "$ns" "$w/PROMOTION" >/dev/null && mv "$w/PROMOTION.sig" "$w/PROMOTION.$2.sig"
}
attempt() { # label -> runs the promotion of $other with the files in $w on repo-sync-a
  on repo-sync-a "rm -rf /root/cr-promo && mkdir /root/cr-promo" >/dev/null
  for f in "$w"/PROMOTION*; do
    [ -e "$f" ] || continue
    ansible repo-sync-a -b -m ansible.builtin.copy -a "src=$f dest=/root/cr-promo/" >/dev/null 2>&1
  done
  r=$(on repo-sync-a "/usr/local/sbin/cloud-ref-repo promote $other /root/cr-promo >/dev/null 2>&1 && echo promoted || echo refused; basename \$(readlink /srv/repo/prod)")
  record "sync.$1" "refused $prod" "$(printf '%s' "$r" | tr '\n' ' ' | sed 's/ $//')"
  rm -f "$w"/PROMOTION*
}
attempt no_request
req "$m"; sign "$HOME/.ssh/cloud-ref-approver-1" approver-1; attempt one_signature
req "$m"; sign "$HOME/.ssh/cloud-ref-approver-1" approver-1; cp "$w/PROMOTION.approver-1.sig" "$w/PROMOTION.approver-2.sig"; attempt same_approver_twice
ssh-keygen -q -t ed25519 -N '' -f "$w/stranger" -C stranger >/dev/null
req "$m"; sign "$HOME/.ssh/cloud-ref-approver-1" approver-1; sign "$w/stranger" approver-2; attempt unknown_key
rm -f "$w/stranger" "$w/stranger.pub"
req "0000000000000000000000000000000000000000000000000000000000000000"
sign "$HOME/.ssh/cloud-ref-approver-1" approver-1; sign "$HOME/.ssh/cloud-ref-approver-2" approver-2; attempt wrong_manifest
on repo-sync-a "rm -rf /root/cr-promo; rm -f /srv/repo/snapshots/$other/PROMOTION*" >/dev/null

echo "==> Negative on repo-serve-a: repo-sync-a root bypasses the gate"
live0=$(on repo-serve-a "readlink /srv/repo/live")
trap 'on repo-sync-a "ln -sfn snapshots/'"$prod"' /srv/repo/prod; /usr/local/sbin/cloud-ref-repo push" >/dev/null; rm -rf "$w"' EXIT INT TERM
r=$(on repo-sync-a "ln -sfn snapshots/$other /srv/repo/prod; /usr/local/sbin/cloud-ref-repo push 2>&1 | tail -1; echo rc=\$?")
record "serve.unapproved_push_refused" yes "$(printf '%s' "$r" | grep -q 'not approved' && echo yes || echo "no ($r)")"
record "serve.live_tree_unchanged" "$live0" "$(on repo-serve-a "readlink /srv/repo/live")"
record "serve.live_prod_still_approved" "snapshots/$prod" "$(on repo-serve-a "readlink /srv/repo/live/prod")"
record "serve.refusal_logged" yes "$(on repo-serve-a "journalctl -q -t cloud-ref-repo-receive --since -5min -p warning -o cat | grep -q 'refused: prod' && echo yes || echo no")"
on repo-sync-a "ln -sfn snapshots/$prod /srv/repo/prod; /usr/local/sbin/cloud-ref-repo push" >/dev/null
trap 'rm -rf "$w"' EXIT
record "restore.prod_link" "snapshots/$prod" "$(on repo-sync-a "readlink /srv/repo/prod")"
record "restore.serve_accepts_again" yes "$(on repo-serve-a "/usr/local/sbin/cloud-ref-promotion-verify /srv/repo/live/\$(readlink /srv/repo/live/prod) >/dev/null && echo yes || echo no")"

printf '{"test":"promotion","timestamp":"%s","checks":[%s],"pass":%s}\n' "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
