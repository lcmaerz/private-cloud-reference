#!/usr/bin/env bash
# pbs-check.sh: per-tenant backups to pbs-b (card pbs-keys, S-01, R-01).
#
#   lab/verify/pbs-check.sh            config + isolation checks
#   lab/verify/pbs-check.sh --drill    + a real encrypted backup of tenant-a-app-01, server-side
#                                        verify, and a restore to scratch VMID 8199 (removed again)
#
# pbs-b:     namespaces tenant-a/tenant-b; each cloudref-<site>@pbs!<tenant> token has exactly
#            DatastoreBackup on its own namespace; prune per namespace (7/4/3), GC daily, verify weekly
# hosts:     storages pbs-<tenant> active, pbs-b fingerprint pinned, client-side key on the host
#            equals the Keychain escrow (compared by hash); daily job for tenant A's VMs on Site A
# tokens:    (from the workstation, with the Keychain secrets) own namespace readable; other
#            namespaces, the root namespace, creating namespaces and GC refused
# drill:     snapshot in tenant-a, disk and config crypt-mode encrypt under the storage's key
#            (manifest sign-only, client log unencrypted: F-37);
#            the tenant-b token can't see it, the tenant-a token can't delete it; verify passes;
#            restore to 8199 (not started) has the disk and a new MAC; 8199 destroyed afterwards
# Writes evidence/pbs-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
drill=0; [ "${1:-}" = --drill ] && drill=1
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
cd "$repo" || exit 1
asudo="sudo -n "; [ "${SITE_A_SSH%@*}" = root ] && asudo=""
bsudo="sudo -n "; [ "${SITE_B_SSH%@*}" = root ] && bsudo=""
ash() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$SITE_A_SSH" "${asudo}bash -s"; }
bsh() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$SITE_B_SSH" "${bsudo}bash -s"; }
psh() { ssh -o BatchMode=yes -o ConnectTimeout=10 "$SITE_B_SSH" "${bsudo}ssh -i /root/cloud-ref/hostplane/id_ed25519 -o BatchMode=yes -o UserKnownHostsFile=/root/cloud-ref/hostplane/known_hosts ops@10.90.252.20 sudo -n bash -s"; }
PBS=https://10.90.252.20:8007/api2/json

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/pbs-$stamp.json"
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
val() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | head -1; }
# API call as a kit token, secret from the Keychain via curl's stdin. -> HTTP code (body in $tmpd/body)
tmpd=$(mktemp -d); trap 'rm -rf "$tmpd"' EXIT
tok() { # site tenant method path [data]
  sec=$(security find-generic-password -s cloud-ref-pbs -a "$1/$2" -w 2>/dev/null)
  printf 'Authorization: PBSAPIToken=cloudref-%s@pbs!%s:%s\n' "$1" "$2" "$sec" | \
    curl -sk -m 15 -o "$tmpd/body" -w '%{http_code}' -X "$3" -H @- ${5:+--data "$5"} "$PBS$4"
  sec=""
}

echo "==> PBS per-tenant backups check"

# --- pbs-b -----------------------------------------------------------------------------
p=$(psh <<'EOF'
echo "ns=$(proxmox-backup-debug api get /admin/datastore/cloud-ref/namespace --output-format json | python3 -c 'import json,sys; print(" ".join(sorted(n["ns"] for n in json.load(sys.stdin) if n["ns"])))')"
proxmox-backup-manager acl list --output-format json | python3 -c '
import json, sys
acl = {}
for a in json.load(sys.stdin):
    if a["ugid"].startswith("cloudref-"):
        acl.setdefault(a["ugid"], []).append("%s:%s" % (a["path"], a["roleid"]))
for k in sorted(acl): print("acl_%s=%s" % (k.replace("@", "_").replace("!", "_"), " ".join(sorted(acl[k]))))'
proxmox-backup-manager prune-job list --output-format json | python3 -c '
import json, sys
for j in json.load(sys.stdin):
    print("prune_%s=%s/%s/%s/%s/%s" % (j["id"], j.get("ns"), j.get("schedule"), j.get("keep-daily"), j.get("keep-weekly"), j.get("keep-monthly")))'
echo "gc=$(proxmox-backup-manager datastore show cloud-ref --output-format json | python3 -c 'import json,sys; print(json.load(sys.stdin).get("gc-schedule"))')"
echo "verify=$(proxmox-backup-manager verify-job list --output-format json | python3 -c 'import json,sys; print(",".join(j["id"]+":"+j.get("schedule","") for j in json.load(sys.stdin)))')"
EOF
)
record pbs.namespaces "tenant-a tenant-b" "$(val "$p" ns)"
record pbs.acl.site_a_tenant_a "/datastore/cloud-ref/tenant-a:DatastoreBackup" "$(val "$p" 'acl_cloudref-site-a_pbs_tenant-a')"
record pbs.acl.site_a_tenant_b "/datastore/cloud-ref/tenant-b:DatastoreBackup" "$(val "$p" 'acl_cloudref-site-a_pbs_tenant-b')"
# DR (V-08): Site B's tenant-A token also reads (restores) what Site A backed up.
record pbs.acl.site_b_tenant_a "/datastore/cloud-ref/tenant-a:DatastoreBackup /datastore/cloud-ref/tenant-a:DatastoreReader" "$(val "$p" 'acl_cloudref-site-b_pbs_tenant-a')"
record pbs.acl.site_b_tenant_b "/datastore/cloud-ref/tenant-b:DatastoreBackup /datastore/cloud-ref/tenant-b:DatastoreReader" "$(val "$p" 'acl_cloudref-site-b_pbs_tenant-b')"
record pbs.prune.tenant_a "tenant-a/daily/7/4/3" "$(val "$p" prune_cloud-ref-tenant-a)"
record pbs.prune.tenant_b "tenant-b/daily/7/4/3" "$(val "$p" prune_cloud-ref-tenant-b)"
record pbs.gc_daily daily "$(val "$p" gc)"
record pbs.verify_weekly "cloud-ref-weekly:weekly" "$(val "$p" verify)"

# --- hosts -----------------------------------------------------------------------------
fp=$(echo "proxmox-backup-manager cert info | sed -n 's/^Fingerprint (sha256): //p'" | psh)
hostinfo() { # tenants...
  for t in "$@"; do
    echo "st_$t=$(pvesm status --storage pbs-$t 2>/dev/null | awk 'NR>1{print $3}')"
    echo "fp_$t=$(pvesh get /storage/pbs-$t --output-format json | python3 -c 'import json,sys; print(json.load(sys.stdin).get("fingerprint",""))')"
    echo "keyhash_$t=$(python3 -I -c 'import base64,hashlib,sys; print(hashlib.sha256(base64.b64encode(open(sys.argv[1]).read().strip().encode())).hexdigest()[:16])' /etc/pve/priv/storage/pbs-$t.enc 2>/dev/null)"
  done
  echo "job=$(pvesh get /cluster/backup/cloud-ref-tenant-a --output-format json 2>/dev/null | python3 -c 'import json,sys; j=json.load(sys.stdin); print("%s/%s/%s/%s" % (j.get("vmid"), j.get("storage"), j.get("schedule"), j.get("enabled", 1)))' 2>/dev/null)"
}
ha=$( { declare -f hostinfo; echo 'hostinfo tenant-a tenant-b'; } | ash)
hb=$( { declare -f hostinfo; echo 'hostinfo tenant-a tenant-b'; } | bsh)
for pair in "a tenant-a" "a tenant-b" "b tenant-a" "b tenant-b"; do
  set -- $pair; s=$1; t=$2
  h=$([ $s = a ] && echo "$ha" || echo "$hb")
  record "site_$s.$t.storage_active" active "$(val "$h" "st_$t")"
  record "site_$s.$t.fingerprint_pinned" "$fp" "$(val "$h" "fp_$t")"
  esc=$(security find-generic-password -s cloud-ref-pbs-key -a "site-$s/$t" -w 2>/dev/null | tr -d '\n' | shasum -a 256 | cut -c1-16)
  record "site_$s.$t.key_escrowed_matches_host" "$(val "$h" "keyhash_$t")" "$esc"
done
record site_a.backup_job_tenant_a "8121/pbs-tenant-a/02:30/1" "$(val "$ha" job)"
record site_b.no_backup_job_without_tenant_vms "" "$(val "$hb" job)"

# --- token isolation -------------------------------------------------------------------
record token.site_a_tenant_a.own_ns 200 "$(tok site-a tenant-a GET '/admin/datastore/cloud-ref/snapshots?ns=tenant-a')"
record token.site_a_tenant_a.other_ns 403 "$(tok site-a tenant-a GET '/admin/datastore/cloud-ref/snapshots?ns=tenant-b')"
record token.site_a_tenant_a.root_ns 403 "$(tok site-a tenant-a GET '/admin/datastore/cloud-ref/snapshots')"
record token.site_a_tenant_a.create_ns 403 "$(tok site-a tenant-a POST '/admin/datastore/cloud-ref/namespace' 'name=evil')"
record token.site_a_tenant_a.start_gc 403 "$(tok site-a tenant-a POST '/admin/datastore/cloud-ref/gc')"
record token.site_a_tenant_b.other_ns 403 "$(tok site-a tenant-b GET '/admin/datastore/cloud-ref/snapshots?ns=tenant-a')"
record token.site_b_tenant_a.own_ns_dr 200 "$(tok site-b tenant-a GET '/admin/datastore/cloud-ref/snapshots?ns=tenant-a')"
record token.site_b_tenant_a.other_ns 403 "$(tok site-b tenant-a GET '/admin/datastore/cloud-ref/snapshots?ns=tenant-b')"
record token.site_b_tenant_b.own_ns_dr 200 "$(tok site-b tenant-b GET '/admin/datastore/cloud-ref/snapshots?ns=tenant-b')"
record token.site_b_tenant_b.other_ns 403 "$(tok site-b tenant-b GET '/admin/datastore/cloud-ref/snapshots?ns=tenant-a')"

# --- drill -----------------------------------------------------------------------------
if [ $drill = 1 ]; then
  echo "    drill: vzdump 8121 -> pbs-tenant-a (encrypted, over wg-oob) ..."
  t0=$(date +%s)
  d=$(echo 'vzdump 8121 --storage pbs-tenant-a --mode snapshot --notes-template "cloud-ref pbs-check drill" >/tmp/cr-vzdump.log 2>&1; echo rc=$?; grep -E "INFO: (transferred|backup is sparse|Duration)" /tmp/cr-vzdump.log | tail -2; rm -f /tmp/cr-vzdump.log' | ash)
  record drill.vzdump_rc 0 "$(val "$d" rc)"
  echo "        backup took $(( $(date +%s) - t0 )) s"
  code=$(tok site-a tenant-a GET '/admin/datastore/cloud-ref/snapshots?ns=tenant-a&backup-type=vm&backup-id=8121')
  snap=$(python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))["data"]
s = max(d, key=lambda x: x["backup-time"])
# Data and config are encrypted; the manifest is sign-only by design, and PBS keeps the
# vzdump client log unencrypted (F-37), so both are reported apart.
data = [f for f in s["files"] if f["filename"] not in ("index.json.blob", "client.log.blob")]
enc = bool(data) and all(f.get("crypt-mode") == "encrypt" for f in data)
mani = next((f.get("crypt-mode") for f in s["files"] if f["filename"] == "index.json.blob"), "")
print("manifest=%s" % mani)
print("clientlog=%s" % next((f.get("crypt-mode") or "none" for f in s["files"] if f["filename"] == "client.log.blob"), "absent"))
print("time=%d" % s["backup-time"]); print("enc=%s" % ("yes" if enc else "no")); print("nfiles=%d" % len(s["files"]))
print("keyfp=%s" % (s.get("fingerprint") or ""))' "$tmpd/body" 2>/dev/null)
  bt=$(val "$snap" time)
  record drill.snapshot_listed 200 "$code"
  record drill.disk_and_config_encrypted yes "$(val "$snap" enc)"
  record drill.manifest_signed sign-only "$(val "$snap" manifest)"
  record drill.client_log_unencrypted_known_F37 none "$(val "$snap" clientlog)"
  keyfp=$(echo "pvesh get /storage/pbs-tenant-a --output-format json | python3 -c 'import json,sys; print(json.load(sys.stdin).get(\"encryption-key\",\"\"))'" | ash)
  record drill.encrypted_with_storage_key "$keyfp" "$(val "$snap" keyfp)"
  record drill.tenant_b_cannot_see_it 403 "$(tok site-a tenant-b GET '/admin/datastore/cloud-ref/snapshots?ns=tenant-a&backup-type=vm&backup-id=8121')"
  record drill.tenant_a_cannot_delete_it 403 "$(tok site-a tenant-a DELETE "/admin/datastore/cloud-ref/snapshots?ns=tenant-a&backup-type=vm&backup-id=8121&backup-time=$bt")"
  v=$(echo 'proxmox-backup-manager verify cloud-ref --ignore-verified false >/tmp/cr-verify.log 2>&1; echo rc=$?; echo errors=$(grep -iE "error|fail|corrupt" /tmp/cr-verify.log | grep -vc "(0 errors)"); echo task=$(grep -c "^TASK OK" /tmp/cr-verify.log); rm -f /tmp/cr-verify.log' | psh)
  record drill.server_verify_rc 0 "$(val "$v" rc)"
  record drill.server_verify_no_errors 0 "$(val "$v" errors)"
  record drill.server_verify_task_ok 1 "$(val "$v" task)"
  echo "    drill: restore to scratch VMID 8199 (not started) ..."
  iso=$(python3 -I -c 'import sys,time; print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(int(sys.argv[1]))))' "$bt")
  r=$(cat <<EOF | ash
qm status 8199 >/dev/null 2>&1 && { echo "pre_existing=yes"; exit 0; }
qmrestore "pbs-tenant-a:backup/vm/8121/$iso" 8199 --unique 1 --storage local >/tmp/cr-restore.log 2>&1; echo rc=\$?
echo status=\$(qm status 8199 | awk '{print \$2}')
echo disk=\$(qm config 8199 | grep -c '^scsi0: local:')
echo mac_new=\$( [ "\$(qm config 8199 | sed -n 's/^net0: [a-z]*=\([0-9A-F:]*\),.*/\1/p')" != "\$(qm config 8121 | sed -n 's/^net0: [a-z]*=\([0-9A-F:]*\),.*/\1/p')" ] && echo yes || echo no)
qm destroy 8199 --purge 1 --destroy-unreferenced-disks 1 >/dev/null 2>&1; echo removed=\$(qm status 8199 >/dev/null 2>&1 && echo no || echo yes)
rm -f /tmp/cr-restore.log
EOF
)
  record drill.restore_scratch_free "" "$(val "$r" pre_existing)"
  record drill.restore_rc 0 "$(val "$r" rc)"
  record drill.restored_not_started stopped "$(val "$r" status)"
  record drill.restored_disk_present 1 "$(val "$r" disk)"
  record drill.restored_new_mac yes "$(val "$r" mac_new)"
  record drill.scratch_removed yes "$(val "$r" removed)"
fi

printf '{"test":"pbs","drill":%s,"timestamp":"%s","checks":[%s],"pass":%s}\n' "$([ $drill = 1 ] && echo true || echo false)" "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
