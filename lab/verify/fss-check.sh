#!/usr/bin/env bash
# fss-check.sh: host journal sealing across rotations (card fss-rotation, RFC F-60).
#
#   lab/verify/fss-check.sh
#
# systemd 257's journald writes a repeated same-epoch tag when it closes a sealed journal within a
# 15-minute interval; journalctl --verify then rejects the file (SEALED_CONTINUOUS, systemd#28886)
# although every earlier tag verifies. hostplane-check accepts such a file only under a narrow
# rule. This drill shows the rule holds both ways, with each host's offline key from the Keychain:
#  1. each host's journal is rotated (journald's own client request: a new sealed file starts,
#     the old one closes); every closed sealed file is either clean or shows exactly the repeated
#     final epoch;
#  2. a copy of a closed sealed file with one byte flipped in a log message's text (sealed data)
#     is rejected by the same rule (tampering is not mistaken for the rotation artefact); the copy
#     is removed.
# Writes evidence/fss-<timestamp>.json (local, gitignored). Bash 3.2.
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
out="evidence/fss-$stamp.json"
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
hostsh() { # site -> bash -s as root on that PVE host
  local t; t=$([ "$1" = a ] && echo "$SITE_A_SSH" || echo "$SITE_B_SSH")
  local s="sudo -n "; [ "${t%@*}" = root ] && s=""
  ssh -o BatchMode=yes -o ConnectTimeout=10 "$t" "${s}bash -s" 2>/dev/null
}
# The classification hostplane-check uses: clean | tolerated | bad (as a shell function, sent first).
CLASSIFY='
classify() { # file -> clean|tolerated|bad
  local f=$1 hdr out rc tags last errs rep
  hdr=$(journalctl --header --file "$f" 2>/dev/null)
  out=$(SYSTEMD_LOG_LEVEL=debug journalctl --verify --verify-key="$k" --file "$f" 2>&1); rc=$?
  [ $rc = 0 ] && { echo clean; return; }
  tags=$(printf "%s\n" "$hdr" | sed -n "s/^Tag objects: //p")
  last=$(printf "%s\n" "$out" | sed -n "s/.*Checking tag \([0-9]*\)\.\.\..*/\1/p" | tail -1)
  errs=$(printf "%s\n" "$out" | grep -vE "Checking tag [0-9]+\.\.\.|^PASS|^FAIL:|File corruption detected|has sealing enabled|^[0-9a-f]+: Epoch sequence not continuous" | grep -ciE "error|invalid|fail|corrupt|mismatch|tamper|not continuous")
  rep=$(printf "%s\n" "$out" | grep -cE "^[0-9a-f]+: Epoch sequence not continuous \(([0-9]+) vs \1\)$")
  if [ "$rep" = 1 ] && [ "$errs" = 0 ] && [ -n "$last" ] && [ "$tags" = $((last + 1)) ]; then echo tolerated; else echo bad; fi
}'

for s in a b; do
  key=$(security find-generic-password -s cloud-ref-fss -a "site-$s/host" -w 2>/dev/null)
  [ -n "$key" ] || { record "site_$s.key_in_keychain" yes no; continue; }
  r=$( { echo 'read -r k'; printf '%s\n' "$key"; printf '%s\n' "$CLASSIFY"; cat <<'EOF'
d=/var/log/journal/$(cat /etc/machine-id)
journalctl --rotate >/dev/null 2>&1; sleep 2
echo "active_sealed=$(journalctl --header --file "$d/system.journal" | grep -c 'Compatible flags:.*SEALED')"
for f in "$d"/system@*.journal; do
  hdr=$(journalctl --header --file "$f" 2>/dev/null)
  printf '%s\n' "$hdr" | grep -q 'Compatible flags:.*SEALED' || continue
  printf '%s\n' "$hdr" | grep -q '^State: ARCHIVED' || continue
  echo "closed $(classify "$f")"
done
# Tamper drill on a copy of the newest closed sealed file.
src=$(for f in $(ls -t "$d"/system@*.journal); do journalctl --header --file "$f" 2>/dev/null | grep -q 'Compatible flags:.*SEALED' && { echo "$f"; break; }; done)
w=$(mktemp -d /root/cloud-ref-fss-drill.XXXXXX); c="$w/$(basename "$src")"
cp --preserve=all "$src" "$c"
# The flip goes into sealed data: the text of a MESSAGE= field past the middle of the file. A flip
# at a fixed offset can land in alignment padding or in fields journald leaves out of the seal
# (hash-chain pointers), and then proves nothing (F-72).
python3 - "$c" <<'PY'
import os, sys
p = sys.argv[1]
d = open(p, "rb").read()
i = d.find(b"MESSAGE=", len(d) // 2)
if i < 0:
    i = d.find(b"MESSAGE=")
if i < 0:
    sys.exit("no uncompressed MESSAGE= field to tamper with")
off = i + len(b"MESSAGE=") + 2
with open(p, "r+b") as f:
    f.seek(off); b = f.read(1); f.seek(off); f.write(bytes([b[0] ^ 0x5a]))
PY
echo "tampered $(classify "$c")"
rm -rf "$w"
k=
EOF
  } | hostsh $s)
  key=""
  record "site_$s.active_journal_sealed" 1 "$(printf '%s\n' "$r" | sed -n 's/^active_sealed=//p')"
  closed=$(printf '%s\n' "$r" | sed -n 's/^closed //p')
  n=$(printf '%s\n' "$closed" | grep -c .)
  printf '        site-%s: %s closed sealed file(s): %s\n' "$s" "$n" "$(printf '%s\n' "$closed" | sort | uniq -c | tr '\n' ' ' | sed 's/  */ /g')"
  record "site_$s.closed_files_after_rotation" yes "$([ "$n" -ge 1 ] && echo yes || echo no)"
  record "site_$s.no_bad_closed_file" 0 "$(printf '%s\n' "$closed" | grep -c '^bad$')"
  record "site_$s.tampered_copy_rejected" bad "$(printf '%s\n' "$r" | sed -n 's/^tampered //p')"
done

printf '{"test":"fss","timestamp":"%s","checks":[%s],"pass":%s}\n' "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
