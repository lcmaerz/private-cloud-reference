#!/usr/bin/env bash
# v08-check.sh: V-08, restore tenant A's newest backup on Site B (card v08-restore).
#
#   lab/verify/v08-check.sh
#
#  1. A 1 MiB random marker is written in tenant-a-app-01 (8121) and its sha256 noted; pve-site-a
#     backs the VM up to pbs-b (storage pbs-tenant-a, Site A's client-side key).
#  2. DR on Site B as after a loss of Site A: Site A's tenant-A key comes from the operator's
#     escrow (Keychain cloud-ref-pbs-key / site-a/tenant-a) into a temporary restore storage on
#     pve-site-b (Site B's tenant-A token, DatastoreReader on the namespace); Site B's own key
#     cannot decrypt the backup.
#  3. The newest backup is restored to 8230, its NIC moved to the DR VNet (vnetadr) with the link
#     down: no network at all. Before boot the marker is read from the restored disk read-only
#     (loop device, ro mount) and must have the same sha256. The VM boots; the guest agent answers.
#     RTO = start of the restore to the agent's answer (target: 15 min, data on pbs-b at Site B).
#  4. Everything temporary goes (also on interrupt): VM 8230, the restore storage, the key copy,
#     the marker.
# Writes evidence/v08-<timestamp>.json (local, gitignored). Bash 3.2.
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
out="evidence/v08-$stamp.json"
json_escape() { printf '%s' "$1" | tr -d '\r' | tr '\n' ' ' | sed 's/\\/\\\\/g; s/"/\\"/g'; }
checks=""
all_pass=true
notes=""
record() { # name expected actual
  pass=false
  [ "$2" = "$3" ] && pass=true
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
hostb() { local s="sudo -n "; [ "${SITE_B_SSH%@*}" = root ] && s=""; ssh -o BatchMode=yes "$SITE_B_SSH" "${s}bash -s" 2>&1; }
SRC=8121; DR=8230; RS=pbs-dr-tenant-a; VS=${SITE_B_VM_STORAGE:?SITE_B_VM_STORAGE}
cleanup() {
  hostb <<EOF >/dev/null
qm stop $DR --skiplock 1 >/dev/null 2>&1; qm destroy $DR --purge 1 --skiplock 1 >/dev/null 2>&1
qm stop $((DR + 1)) --skiplock 1 >/dev/null 2>&1; qm destroy $((DR + 1)) --purge 1 --skiplock 1 >/dev/null 2>&1
umount /mnt/cloud-ref-v08 2>/dev/null; rmdir /mnt/cloud-ref-v08 2>/dev/null
for l in \$(losetup -j /dev/null 2>/dev/null | cut -d: -f1); do :; done
pvesm remove $RS >/dev/null 2>&1
rm -f /etc/pve/priv/storage/$RS.enc /etc/pve/priv/storage/$RS.pw
EOF
  on tenant-a-app-01 "rm -f /var/lib/cloud-ref/v08-marker" >/dev/null
}
trap cleanup EXIT INT TERM

echo "==> 1. Marker and a fresh backup on Site A"
sha=$(on tenant-a-app-01 "install -d -m 0755 /var/lib/cloud-ref && head -c 1048576 /dev/urandom > /var/lib/cloud-ref/v08-marker && sync && sha256sum /var/lib/cloud-ref/v08-marker | cut -c1-64")
record "marker.written" 64 "${#sha}"
tb=$(date +%s)
bk=$(hosta <<EOF
vzdump $SRC --storage pbs-tenant-a --mode snapshot --quiet 1 >/dev/null 2>&1; echo rc=\$?
pvesm list pbs-tenant-a --vmid $SRC | awk 'NR > 1 {print \$1}' | sort | tail -1
EOF
)
note "backup on Site A: $(( $(date +%s) - tb )) s"
record "backup.site_a_ok" "rc=0" "$(printf '%s\n' "$bk" | grep '^rc=')"
vol=$(printf '%s\n' "$bk" | grep '^pbs-tenant-a:' | tail -1); bts=${vol##*/}
record "backup.newer_than_drill_start" yes "$(python3 -I -c "import calendar,sys,time; t=calendar.timegm(time.strptime(sys.argv[1], '%Y-%m-%dT%H:%M:%SZ')); print('yes' if t >= int(sys.argv[2]) - 60 else 'no')" "$bts" "$tb")"

echo "==> 2. Restore storage on Site B with Site A's key from the escrow"
keyb64=$(security find-generic-password -s cloud-ref-pbs-key -a site-a/tenant-a -w 2>/dev/null)
record "escrow.key_in_keychain" yes "$([ -n "$keyb64" ] && echo yes || echo no)"
# bash -s reads its script line by line: the read comes first, then the key line it consumes.
r=$( { echo 'read -r k'; printf '%s\n' "$keyb64"; cat <<EOF
fp=\$(awk '/^pbs: pbs-tenant-a\$/ {f=1} f && \$1 == "fingerprint" {print \$2; exit}' /etc/pve/storage.cfg)
pvesm add pbs $RS --server 10.90.252.20 --datastore cloud-ref --namespace tenant-a --username 'cloudref-site-b@pbs!tenant-a' --fingerprint "\$fp" --content backup --disable 1 >/dev/null
( umask 077; cp /etc/pve/priv/storage/pbs-tenant-a.pw /etc/pve/priv/storage/$RS.pw; printf '%s' "\$k" | base64 -d > /etc/pve/priv/storage/$RS.enc ); k=
pvesm set $RS --disable 0 >/dev/null
echo "active=\$(pvesm status --storage $RS | awk 'NR > 1 {print \$3}')"
echo "visible=\$(pvesm list $RS --vmid $SRC | grep -c '$bts')"
EOF
} | hostb)
keyb64=""
record "dr.restore_storage_active" active "$(printf '%s\n' "$r" | sed -n 's/^active=//p')"
record "dr.site_b_token_sees_site_a_backup" 1 "$(printf '%s\n' "$r" | sed -n 's/^visible=//p')"

echo "==> 3. Restore, integrity before boot, isolated boot"
r=$(hostb <<EOF
t0=\$(date +%s)
qmrestore $RS:backup/vm/$SRC/$bts $DR --storage $VS --unique 1 >/tmp/cloud-ref-v08-restore.log 2>&1; echo restore_rc=\$?
echo restore_s=\$(( \$(date +%s) - t0 ))
mac=\$(qm config $DR | sed -n 's/^net0: virtio=\([0-9A-F:]*\),.*/\1/p')
qm set $DR --name tenant-a-dr-v08 --onboot 0 --net0 "virtio=\$mac,bridge=vnetadr,link_down=1" >/dev/null; echo net0=\$(qm config $DR | sed -n 's/^net0: //p')
disk=\$(qm config $DR | sed -n 's/^scsi0: \([^,]*\),.*/\1/p'); dev=\$(pvesm path "\$disk")
echo disk_gib=\$(( \$(blockdev --getsize64 "\$dev") / 1073741824 ))
loop=\$(losetup -r -P -f --show "\$dev"); sleep 1
mkdir -p /mnt/cloud-ref-v08; got=none
for p in \${loop}p*; do
  mount -o ro,norecovery,nouuid "\$p" /mnt/cloud-ref-v08 2>/dev/null || mount -o ro "\$p" /mnt/cloud-ref-v08 2>/dev/null || continue
  [ -f /mnt/cloud-ref-v08/var/lib/cloud-ref/v08-marker ] && got=\$(sha256sum /mnt/cloud-ref-v08/var/lib/cloud-ref/v08-marker | cut -c1-64)
  umount /mnt/cloud-ref-v08
  [ "\$got" != none ] && break
done
losetup -d "\$loop"; rmdir /mnt/cloud-ref-v08
echo marker=\$got
qm start $DR >/dev/null 2>&1; echo start_rc=\$?
for i in \$(seq 1 60); do qm agent $DR ping >/dev/null 2>&1 && break; sleep 5; done
qm agent $DR ping >/dev/null 2>&1 && echo agent=yes || echo agent=no
echo rto_s=\$(( \$(date +%s) - t0 ))
echo hostname=\$(qm agent $DR get-host-name 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["host-name"])' 2>/dev/null)
EOF
)
record "restore.ok" "restore_rc=0" "$(printf '%s\n' "$r" | grep '^restore_rc=')"
note "restore $(printf '%s\n' "$r" | sed -n 's/^restore_s=//p') s, disk $(printf '%s\n' "$r" | sed -n 's/^disk_gib=//p') GiB"
record "isolated.link_down_on_dr_vnet" yes "$(printf '%s\n' "$r" | sed -n 's/^net0=//p' | grep -q 'bridge=vnetadr.*link_down=1' && echo yes || echo no)"
record "integrity.marker_sha256_matches" "$sha" "$(printf '%s\n' "$r" | sed -n 's/^marker=//p')"
record "boot.started" "start_rc=0" "$(printf '%s\n' "$r" | grep '^start_rc=')"
record "boot.guest_agent_answers" yes "$(printf '%s\n' "$r" | sed -n 's/^agent=//p')"
record "boot.is_tenant_a_app" tenant-a-app-01 "$(printf '%s\n' "$r" | sed -n 's/^hostname=//p' | cut -d. -f1)"
rto=$(printf '%s\n' "$r" | sed -n 's/^rto_s=//p')
note "RTO (restore start to guest agent): ${rto:-?} s"
# Only a restore that booted counts against the RTO.
ok=$(printf '%s\n' "$r" | grep -c -E '^(restore_rc=0|agent=yes)$')
record "rto.under_15_min" yes "$([ "$ok" = 2 ] && [ "${rto:-9999}" -lt 900 ] && echo yes || echo "no (${rto} s, restore and boot ok: $ok of 2)")"

echo "==> 4. Site B's own key cannot decrypt Site A's backup"
r=$(hostb <<EOF
qmrestore pbs-tenant-a:backup/vm/$SRC/$bts $((DR + 1)) --storage $VS --unique 1 >/tmp/cloud-ref-v08-wrongkey.log 2>&1; echo rc=\$?
grep -m1 -iE 'key|decrypt|fingerprint|mismatch' /tmp/cloud-ref-v08-wrongkey.log | cut -c1-120
qm destroy $((DR + 1)) --purge 1 --skiplock 1 >/dev/null 2>&1; rm -f /tmp/cloud-ref-v08-*.log
EOF
)
record "wrong_key.restore_refused" yes "$(printf '%s\n' "$r" | grep -q '^rc=[1-9]' && echo yes || echo no)"
note "wrong key: $(printf '%s\n' "$r" | sed -n 2p)"

echo "==> 5. Cleanup"
cleanup; trap - EXIT INT TERM
r=$(hostb <<EOF
echo vm=\$(qm status $DR >/dev/null 2>&1 && echo present || echo gone)
echo storage=\$(grep -c "^pbs: $RS\$" /etc/pve/storage.cfg)
echo keyfile=\$(ls /etc/pve/priv/storage/$RS.enc 2>/dev/null | wc -l)
EOF
)
record "cleanup.vm_gone" gone "$(printf '%s\n' "$r" | sed -n 's/^vm=//p')"
record "cleanup.restore_storage_gone" 0 "$(printf '%s\n' "$r" | sed -n 's/^storage=//p')"
record "cleanup.site_a_key_gone_from_site_b" 0 "$(printf '%s\n' "$r" | sed -n 's/^keyfile=//p')"

printf '{"test":"v08","timestamp":"%s","notes":"%s","checks":[%s],"pass":%s}\n' "$ts" "$(json_escape "${notes# }")" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
