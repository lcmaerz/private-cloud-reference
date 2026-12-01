#!/usr/bin/env bash
# pbs-keys.sh: wire a site's PVE host to pbs-b, one storage per tenant (card pbs-keys).
#
#   lab/workstation/pbs-keys.sh site-a|site-b
#
# 1. Token secrets: each pending cloudref-<site>@pbs!<tenant> secret on pve-site-b
#    (/root/cloud-ref/pbs/, written by the pbs-tenants stage) goes into the login Keychain
#    (service cloud-ref-pbs, account <site>/<tenant>), is proven to authenticate against
#    pbs-b, and only then is the host copy deleted.
# 2. Storages: the pbs-storage stage runs on the site's host with the secrets on stdin and
#    pbs-b's certificate fingerprint pinned (read from pbs-b through pve-site-b).
# 3. Escrow: each storage's client-side encryption key (/etc/pve/priv/storage/pbs-<tenant>.enc,
#    generated on the host) is copied into the Keychain (service cloud-ref-pbs-key, account
#    <site>/<tenant>; base64 of the JSON key file) and compared. Without it, that tenant's backups can't be restored once
#    the host is lost. Keychain only (operator decision; ASM-06 applies).
# Secrets pass through this process's memory and stdin only: never argv, never the screen.
# Bash 3.2.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
case "${1:-}" in
  site-a) site="site-a"; oob=10.90.253.1 ;;
  site-b) site="site-b"; oob=10.90.253.2 ;;
  *) echo "usage: $0 site-a|site-b" >&2; exit 2 ;;
esac
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
case "$site" in site-a) target=${SITE_A_SSH:-} ;; *) target=${SITE_B_SSH:-} ;; esac
b_target=${SITE_B_SSH:-}
[ -n "$target" ] && [ -n "$b_target" ] || { echo "set SITE_A_SSH / SITE_B_SSH in .env" >&2; exit 1; }

# The bootstrap script on the target host (as push-stage.sh does).
ssh -o BatchMode=yes "$target" 'mkdir -p ~/cloud-ref && chmod 700 ~/cloud-ref' </dev/null
scp -q "$repo/lab/bootstrap-pve-host.sh" "$target:cloud-ref/bootstrap-pve-host.sh"

python3 -I - "$site" "$oob" "$target" "$b_target" <<'PY'
import base64, re, subprocess, sys
site, oob, target, b_target = sys.argv[1:5]
tenants = {"site-a": ["tenant-a", "tenant-b"], "site-b": ["tenant-a", "tenant-b"]}[site]
def sudo(t): return "" if t.split("@")[0] == "root" else "sudo -n "
def ssh(t, cmd, inp=None):
    return subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", t, cmd],
                          input=inp, capture_output=True, text=True)
def kc_get(service, account):
    return subprocess.run(["security", "find-generic-password", "-s", service, "-a", account, "-w"],
                          capture_output=True, text=True).stdout.strip()
def kc_put(service, account, label, value):
    cmd = 'add-generic-password -U -s %s -a "%s" -l "%s" -w "%s"\n' % (service, account, label, value)
    subprocess.run(["security", "-i"], input=cmd, capture_output=True, text=True)
    return kc_get(service, account) == value
def pbs_auth(user_tok, secret):
    r = subprocess.run(["curl", "-sk", "-m", "10", "-o", "/dev/null", "-w", "%{http_code}", "-H", "@-",
                        "https://10.90.252.20:8007/api2/json/version"],
                       input="Authorization: PBSAPIToken=%s:%s\n" % (user_tok, secret), capture_output=True, text=True)
    return r.stdout
failed = False

# pbs-b's certificate fingerprint, read through pve-site-b (host-plane admin key).
hp = "ssh -i /root/cloud-ref/hostplane/id_ed25519 -o BatchMode=yes -o UserKnownHostsFile=/root/cloud-ref/hostplane/known_hosts ops@10.90.252.20 "
fp = ssh(b_target, sudo(b_target) + hp + "\"sudo -n proxmox-backup-manager cert info\" 2>/dev/null").stdout
m = re.search(r"Fingerprint \(sha256\): (([0-9a-f]{2}:){31}[0-9a-f]{2})", fp)
if not m:
    sys.exit("could not read pbs-b's certificate fingerprint")
fp = m.group(1)
print("  pbs-b fingerprint %s" % fp)

# 1. Token secrets into the Keychain.
for t in tenants:
    acct, tok = "%s/%s" % (site, t), "cloudref-%s@pbs!%s" % (site, t)
    remote = "/root/cloud-ref/pbs/%s-%s.secret" % (site, t)
    r = ssh(b_target, sudo(b_target) + "cat %s 2>/dev/null" % remote)
    if r.returncode == 0 and r.stdout.strip():
        sec = r.stdout.strip()
        if not re.match(r"^[0-9a-f-]{36}$", sec):
            print("  %s: FAIL, pending file holds no token secret; left in place" % tok); failed = True; continue
        ok = kc_put("cloud-ref-pbs", acct, "cloud-ref PBS token %s" % tok, sec)
        code = pbs_auth(tok, sec); sec = None
        if not ok or code != "200":
            print("  %s: FAIL, Keychain %s, pbs-b auth HTTP %s; host copy kept" % (tok, "ok" if ok else "mismatch", code)); failed = True; continue
        ssh(b_target, sudo(b_target) + "rm -f %s" % remote)
        print("  %s: secret in Keychain (cloud-ref-pbs / %s), authenticates, host copy deleted" % (tok, acct))
    elif kc_get("cloud-ref-pbs", acct):
        print("  %s: secret already in Keychain" % tok)
    else:
        print("  %s: FAIL, no secret pending and none in Keychain (run the pbs-tenants stage)" % tok); failed = True
if failed:
    sys.exit(1)

# 2. Storages on the site's host: secrets on stdin.
lines = "".join("%s %s\n" % (t, kc_get("cloud-ref-pbs", "%s/%s" % (site, t))) for t in tenants)
r = ssh(target, sudo(target) + "env WG_OOB_ADDR=%s/24 PBS_FINGERPRINT=%s bash ~/cloud-ref/bootstrap-pve-host.sh pbs-storage" % (oob, fp), lines)
lines = None
# The stage prints no secrets; show all of it (pvesm errors don't start with "[").
for l in (r.stdout + r.stderr).splitlines():
    if l.strip() and "setlocale" not in l: print("    " + l)
if r.returncode != 0:
    sys.exit("pbs-storage failed on %s" % site)

# 3. Escrow the client-side encryption keys.
for t in tenants:
    acct = "%s/%s" % (site, t)
    k = ssh(target, sudo(target) + "cat /etc/pve/priv/storage/pbs-%s.enc" % t).stdout.strip()
    if '"kdf"' not in k and '"key"' not in k:
        print("  pbs-%s: FAIL, no encryption key on the host" % t); failed = True; continue
    k = base64.b64encode(k.encode()).decode()   # the JSON's quotes would break `security -i`
    if kc_get("cloud-ref-pbs-key", acct) == k:
        print("  pbs-%s: encryption key already escrowed (cloud-ref-pbs-key / %s)" % (t, acct))
    elif kc_put("cloud-ref-pbs-key", acct, "cloud-ref PBS encryption key %s" % acct, k):
        print("  pbs-%s: encryption key escrowed in Keychain (cloud-ref-pbs-key / %s), matches the host" % (t, acct))
    else:
        print("  pbs-%s: FAIL, Keychain does not return the key" % t); failed = True
    k = None
sys.exit(1 if failed else 0)
PY
