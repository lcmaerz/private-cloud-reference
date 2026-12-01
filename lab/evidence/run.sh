#!/usr/bin/env bash
# run.sh: scheduled evidence runner (card evidence-runner, DORA Art. 25).
#
#   lab/evidence/run.sh daily|weekly [--no-upload]
#
# Runs every suite of the cadence (lab/evidence/suites.conf) from the operator workstation (its
# Keychain holds the drills' secrets, wg-oob reaches the hosts), one after another:
#  1. preflight: wg-oob reaches both hosts (else the run fails as a whole);
#  2. per suite: log + the evidence JSON files it writes, its exit code, failed checks; a suite
#     passes if it exits 0, or if every failed check is listed in lab/evidence/accepted.conf;
#  3. the run directory evidence/runs/<stamp>-<cadence>/ (summary.json, summary.txt, logs,
#     reports) is bundled (tar.gz), hashed and signed with the evidence key
#     (~/.ssh/cloud-ref-evidence, ssh-keygen -Y, namespace cloud-ref-evidence);
#  4. the bundle goes to audit-sink-b (through pve-site-b's host-plane admin key), which checks
#     the signature against the key installed by install-schedule.sh and appends it to a hash-
#     chained manifest (each line carries the sha256 of the line before: no silent deletion or
#     reordering);
#  5. any failed suite pages through the self-hosted ntfy (suites named, nothing else), and the
#     Healthchecks check cloud-ref-evidence gets a success or /fail ping (a run that never
#     happens pages by its absence).
# One run at a time (lock). Test mode: EVIDENCE_SUITES=<file> runs another suite list without
# archive, dead-man ping or page. Bash 3.2.
set -u
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
cadence=${1:-}
case "$cadence" in daily|weekly) ;; *) echo "usage: $0 daily|weekly [--no-upload]" >&2; exit 2 ;; esac
upload=1; [ "${2:-}" = --no-upload ] && upload=0
# Test mode (EVIDENCE_SUITES=<file>): another suite list; no archive, no dead-man ping, no page.
suites="${EVIDENCE_SUITES:-$here/suites.conf}"; testmode=0
[ -n "${EVIDENCE_SUITES:-}" ] && { testmode=1; upload=0; }
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
# Under launchd: the user's ssh-agent (launchd provides the socket) with the keys whose
# passphrases sit in the macOS Keychain loaded, so SSH works without a prompt after a reboot.
[ -n "${SSH_AUTH_SOCK:-}" ] || SSH_AUTH_SOCK=$(launchctl getenv SSH_AUTH_SOCK 2>/dev/null)
export SSH_AUTH_SOCK
/usr/bin/ssh-add --apple-load-keychain -q >/dev/null 2>&1 || true

lock="$repo/evidence/.runner.lock"
mkdir -p "$repo/evidence/runs"
# Wait (up to 4 h) for a run still in progress, e.g. Sunday's weekly run behind the daily one.
w=0
until mkdir "$lock" 2>/dev/null; do
  [ $w -ge 14400 ] && { echo "another evidence run has held $lock for 4 h" >&2; exit 3; }
  sleep 60; w=$((w + 60))
done
trap 'rmdir "$lock" 2>/dev/null' EXIT

stamp=$(date -u +%Y%m%dT%H%M%SZ)
run="$repo/evidence/runs/$stamp-$cadence"
mkdir -p "$run/logs" "$run/reports"
started=$(date -u +%Y-%m-%dT%H:%M:%SZ)
results=""; failed=""; nfail=0; n=0

add() { # name rc pass duration failed_checks accepted
  [ -n "$results" ] && results="$results,"
  results="$results{\"suite\":\"$1\",\"rc\":$2,\"pass\":$3,\"seconds\":$4,\"failed_checks\":\"$5\",\"accepted\":\"$6\"}"
}

echo "==> evidence run $cadence ($stamp)"
pre=0
for s in site-a site-b; do lab/verify/wg-oob-check.sh "$s" > "$run/logs/preflight-$s.log" 2>&1 || pre=1; done
if [ $pre != 0 ]; then
  add preflight-wg-oob 1 false 0 "wg-oob unreachable" ""; failed="preflight-wg-oob"; nfail=1
else
  while IFS='|' read -r cad name cmd; do
    case "$cad" in ''|\#*) continue ;; esac
    [ "$cad" = "$cadence" ] || continue
    n=$((n + 1))
    marker="$run/.start-$name"; touch "$marker"; sleep 1
    t0=$(date +%s)
    printf '  %-26s ' "$name"
    # Stock macOS bash 3.2 (/bin/bash), whatever PATH says: the runner proves the scripts' bash 3.2
    # rule (F-69: Homebrew's bash 5 first in PATH hid three scripts bash 3.2 cannot parse).
    # shellcheck disable=SC2086
    /bin/bash $cmd > "$run/logs/$name.log" 2>&1 </dev/null; rc=$?
    secs=$(( $(date +%s) - t0 ))
    # Reports this suite wrote (written after its start marker).
    find "$repo/evidence" -maxdepth 1 -name '*.json' -newer "$marker" -exec cp {} "$run/reports/" \;
    fc=$(grep -E '^  FAIL  ' "$run/logs/$name.log" | sed -E 's/^  FAIL  ([^ ]+).*/\1/' | sort -u | tr '\n' ' ' | sed 's/ $//')
    acc=""; pass=false
    if [ $rc = 0 ]; then pass=true
    elif [ -n "$fc" ]; then
      left=""
      for c in $fc; do
        reason=$(awk -F'|' -v s="$name" -v c="$c" '$1 == s && $2 == c {print $3}' "$here/accepted.conf")
        if [ -n "$reason" ]; then acc="$acc$c ($reason); "; else left="$left $c"; fi
      done
      [ -z "$left" ] && pass=true
    fi
    rm -f "$marker"
    add "$name" "$rc" "$pass" "$secs" "$fc" "$acc"
    if [ "$pass" = true ]; then echo "PASS (${secs} s)${acc:+, accepted: ${acc%; }}"; else echo "FAIL (${secs} s): ${fc:-exit $rc}"; failed="$failed $name"; nfail=$((nfail + 1)); fi
  done < "$suites"
fi

finished=$(date -u +%Y-%m-%dT%H:%M:%SZ)
ok=true; [ $nfail = 0 ] || ok=false
printf '{"runner":"cloud-ref evidence","cadence":"%s","started":"%s","finished":"%s","suites":%d,"failed":%d,"pass":%s,"results":[%s]}\n' \
  "$cadence" "$started" "$finished" "$n" "$nfail" "$ok" "$results" > "$run/summary.json"
{ echo "cloud-ref evidence run $cadence $stamp: $n suites, $nfail failed (${started} .. ${finished})"
  python3 -I -c 'import json,sys; [print("%-26s %-4s %5ss %s%s" % (r["suite"], "PASS" if r["pass"] else "FAIL", r["seconds"], r["failed_checks"], ("  accepted: " + r["accepted"]) if r["accepted"] else "")) for r in json.load(open(sys.argv[1]))["results"]]' "$run/summary.json"
} > "$run/summary.txt"
cat "$run/summary.txt" | head -1

# Bundle, hash, sign.
bundle="$repo/evidence/runs/$stamp-$cadence.tar.gz"
tar -C "$repo/evidence/runs" -czf "$bundle" "$stamp-$cadence"
sha=$(shasum -a 256 "$bundle" | cut -c1-64)
ssh-keygen -Y sign -q -f "$HOME/.ssh/cloud-ref-evidence" -n cloud-ref-evidence "$bundle" >/dev/null
echo "    bundle $(basename "$bundle") sha256 ${sha:0:16}... signed"

# Off the workstation: audit-sink-b verifies and appends to the hash-chained manifest.
up=skipped
if [ $upload = 1 ]; then
  s="sudo -n "; [ "${SITE_B_SSH%@*}" = root ] && s=""
  b64=$(base64 < "$bundle" | tr -d '\n'); sg=$(base64 < "$bundle.sig" | tr -d '\n')
  up=$( { echo "B=$b64"; echo "S=$sg"; cat <<EOF
set -eu
d=/var/lib/cloud-ref/evidence; n=$stamp-$cadence.tar.gz
[ -d "\$d" ] && [ -s "\$d/signers" ] || { echo "no evidence store (run lab/evidence/install-schedule.sh)"; exit 1; }
printf '%s' "\$B" | base64 -d > "\$d/.in.\$\$"; printf '%s' "\$S" | base64 -d > "\$d/.in.\$\$.sig"; B=; S=
ssh-keygen -Y verify -f "\$d/signers" -I evidence-runner -n cloud-ref-evidence -s "\$d/.in.\$\$.sig" < "\$d/.in.\$\$" >/dev/null 2>&1 \
  || { rm -f "\$d/.in.\$\$" "\$d/.in.\$\$.sig"; echo "signature refused"; exit 1; }
[ "\$(sha256sum < "\$d/.in.\$\$" | cut -c1-64)" = "$sha" ] || { rm -f "\$d/.in.\$\$" "\$d/.in.\$\$.sig"; echo "hash mismatch"; exit 1; }
mv "\$d/.in.\$\$" "\$d/\$n"; mv "\$d/.in.\$\$.sig" "\$d/\$n.sig"; chmod 0440 "\$d/\$n" "\$d/\$n.sig"
prev=\$(tail -1 "\$d/manifest" 2>/dev/null | sha256sum | cut -c1-64)
echo "\$(date -u +%Y-%m-%dT%H:%M:%SZ) \$n $sha $cadence pass=$ok prev=\$prev" >> "\$d/manifest"
echo stored
EOF
  } | ssh -o BatchMode=yes "$SITE_B_SSH" "${s}ssh -i /root/cloud-ref/hostplane/id_ed25519 -o BatchMode=yes -o UserKnownHostsFile=/root/cloud-ref/hostplane/known_hosts ops@10.90.252.21 'sudo -n bash -s'" 2>/dev/null | tail -1)
  b64=""; sg=""
  echo "    archive on audit-sink-b: ${up:-no answer}"
  [ "$up" = stored ] || { ok=false; failed="$failed archive-upload"; nfail=$((nfail + 1)); }
fi

# Page on failure (self-hosted ntfy, pager token from the Keychain on curl's stdin).
if [ "$ok" != true ] && [ $testmode = 0 ]; then
  box=$(sed -n 's/^NTFY_SSH=//p' "$repo/.env" | sed 's/.*@//')
  security find-generic-password -s cloud-ref-ntfy -a pager-token -w 2>/dev/null | python3 -I -c '
import sys
print("header = \"Authorization: Bearer %s\"" % sys.stdin.read().strip())
print("header = \"Title: evidence run FAILED (%s)\"" % sys.argv[2])
print("header = \"Priority: 4\"")
print("header = \"Tags: warning\"")
print("data = \"failed:%s; report evidence/runs/%s\"" % (sys.argv[3], sys.argv[4]))
print("url = \"http://%s:2586/cloud-ref-alerts\"" % sys.argv[1])' "$box" "$cadence" "$failed" "$stamp-$cadence" \
    | curl -fsS -m 20 -o /dev/null -K - 2>/dev/null && echo "    paged: failed:$failed" || echo "    page FAILED"
fi
# Dead-man: success or /fail for cloud-ref-evidence (a missing run pages by absence).
url=""; [ $testmode = 0 ] && url=$(security find-generic-password -s cloud-ref-deadman -a evidence -w 2>/dev/null || true)
if [ -n "$url" ]; then
  [ "$ok" = true ] || url="$url/fail"
  printf 'url = "%s"\n' "$url" | curl -fsS -m 15 -o /dev/null -K - 2>/dev/null && echo "    dead-man pinged ($([ "$ok" = true ] && echo success || echo fail))"
  url=""
fi
echo "==> $([ "$ok" = true ] && echo PASS || echo FAIL): $run/summary.txt"
[ "$ok" = true ]
