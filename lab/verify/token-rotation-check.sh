#!/usr/bin/env bash
# token-rotation-check.sh: token rotation drill (card token-rotation, INV-02).
#
#   lab/verify/token-rotation-check.sh site-a
#
# Rotates every kit token on the site for real (rotate-tokens with ROTATE_FORCE=1), then:
#   - the old secrets are refused (401) as soon as the host has regenerated them
#   - fetch-tokens.sh puts the new ones in the Keychain; they authenticate (200)
#   - each token's effective permissions are identical before and after
#   - each token has a fresh expiry (more than 80 days), privsep unchanged
#   - tokens-check passes and OpenTofu still plans without drift
# and drills the expiry watch: with WARN_DAYS=100 (drill-tagged) it logs one warning per token.
# Secrets live only in this process's memory (Keychain -> python -> curl stdin): never printed,
# never written. Writes evidence/token-rotation-<site>-<timestamp>.json. Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
case "${1:-}" in
  site-a) api=https://10.90.253.1:8006/api2/json; ssh_var=SITE_A_SSH ;;
  site-b) api=https://10.90.253.2:8006/api2/json; ssh_var=SITE_B_SSH ;;
  *) echo "usage: $0 site-a|site-b" >&2; exit 2 ;;
esac
site=$1
set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
cd "$repo" || exit 1
target=${!ssh_var:-}
sudo="sudo -n "
[ "${target%@*}" = "root" ] && sudo=""

ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/token-rotation-$site-$stamp.json"
echo "==> token rotation drill for $site (rotates all three kit tokens)"

python3 -I - "$site" "$api" "$target" "$sudo" "$repo" "$out" "$ts" <<'PY'
import hashlib, json, subprocess, sys, time

site, api, target, sudo, repo, out, ts = sys.argv[1:8]
users = ["tofu-tenant@pve"] + (["tofu-tenant-b@pve"] if site == "site-a" else []) + ["tofu-platform@pve", "tofu-probe@pve"]
checks = []
def record(name, expected, actual):
    ok = str(expected) == str(actual)
    checks.append({"name": name, "expected": str(expected), "actual": str(actual), "pass": ok})
    print("  %s  %s%s" % ("PASS" if ok else "FAIL", name, "" if ok else " (expected %s, got %s)" % (expected, actual)))
def keychain(user):
    return subprocess.run(["security", "find-generic-password", "-s", "cloud-ref-pve",
                           "-a", "%s/%s!cloud-ref" % (site, user), "-w"],
                          capture_output=True, text=True).stdout.strip()
def call(user, secret, path):
    r = subprocess.run(["curl", "-sk", "-m", "10", "-w", "\n%{http_code}", "-H", "@-", api + path],
                       input="Authorization: PVEAPIToken=%s!cloud-ref=%s\n" % (user, secret),
                       capture_output=True, text=True).stdout
    body, _, code = r.rpartition("\n")
    return code, body
def perms(user, secret):
    code, body = call(user, secret, "/access/permissions")
    if code != "200": return "http %s" % code
    return hashlib.sha256(json.dumps(json.loads(body)["data"], sort_keys=True).encode()).hexdigest()[:16]
def host(script):
    return subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", target, sudo + "bash -s"],
                          input=script, capture_output=True, text=True).stdout
def token_info():
    return {u: host("pveum user token list %s --output-format json" % u) for u in users}

old = {u: keychain(u) for u in users}
for u in users:
    record("before.%s.authenticates" % u.split("@")[0], "200", call(u, old[u], "/version")[0])
p0 = {u: perms(u, old[u]) for u in users}

# Rotate on the host.
r = subprocess.run([repo + "/lab/push-stage.sh", site, "rotate-tokens"], capture_output=True, text=True,
                   env=dict(__import__("os").environ, ROTATE_FORCE="1"))
record("rotate.stage_rc", 0, r.returncode)
record("rotate.three_rotated", 3, r.stdout.count("rotated: new secret"))
for u in users:
    record("between.%s.old_secret_refused" % u.split("@")[0], "401", call(u, old[u], "/version")[0])

# Hand the new secrets to the Keychain.
r = subprocess.run([repo + "/lab/workstation/fetch-tokens.sh", site], capture_output=True, text=True)
record("fetch.rc", 0, r.returncode)
record("fetch.three_proven", 3, r.stdout.count("authenticates, host copy deleted"))
new = {u: keychain(u) for u in users}
info = token_info()
now = time.time()
for u in users:
    s = u.split("@")[0]
    record("after.%s.secret_changed" % s, "yes", "yes" if new[u] and new[u] != old[u] else "no")
    record("after.%s.new_authenticates" % s, "200", call(u, new[u], "/version")[0])
    record("after.%s.old_still_refused" % s, "401", call(u, old[u], "/version")[0])
    record("after.%s.permissions_unchanged" % s, p0[u], perms(u, new[u]))
    t = next((t for t in json.loads(info[u] or "[]") if t["tokenid"] == "cloud-ref"), {})
    days = (t.get("expire", 0) - now) / 86400
    record("after.%s.fresh_expiry_gt_80d" % s, "yes", "yes" if days > 80 else "no (%.1f d)" % days)
    record("after.%s.privsep" % s, 1, t.get("privsep"))
old = new = None

# Downstream still works.
r = subprocess.run([repo + "/lab/verify/tokens-check.sh", site], capture_output=True, text=True)
record("after.tokens_check_rc", 0, r.returncode)
if site == "site-a":
    r = subprocess.run([repo + "/tofu/run.sh", "plan", "-detailed-exitcode", "-input=false", "-no-color",
                        "-var", "power_on=true"], capture_output=True, text=True)
    record("after.tofu_plan_no_drift", 0, r.returncode)

# Expiry watch drill: a 100-day threshold makes every token "expiring".
since = host("date '+%Y-%m-%d %H:%M:%S'").strip()
host("WARN_DAYS=100 DRILL=1 /usr/local/sbin/cloud-ref-token-expiry >/dev/null")
n = host("journalctl -q -t cloud-ref-token-expiry -p warning --since '%s' | grep -c '\\[drill\\].*expiring'" % since).strip()
record("watch.drill_warnings_logged", 3, n)
record("watch.real_run_quiet", 0, host("/usr/local/sbin/cloud-ref-token-expiry | grep -vc 'state=ok'").strip())

ok = all(c["pass"] for c in checks)
with open(out, "w") as f:
    json.dump({"test": "token-rotation", "site": site, "timestamp": ts, "checks": checks, "pass": ok}, f)
print("    evidence: %s/%s" % (repo, out))
print("==> PASS" if ok else "==> FAIL")
sys.exit(0 if ok else 1)
PY
