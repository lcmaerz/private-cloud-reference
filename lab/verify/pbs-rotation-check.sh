#!/usr/bin/env bash
# pbs-rotation-check.sh: pbs-b token expiry and rotation drill (card pbs-token-rotation).
#
#   lab/verify/pbs-rotation-check.sh
#
# Rotates pbs-b's tenant tokens for real:
#  1. every token has an expiry (no TokenNeverExpires) and authenticates with its Keychain secret;
#  2. tenant B's token is set to expire in 2 days: TokenExpiring turns pending for it (the rule
#     matches; paging itself is proven by the paging drills); pbs-rotate with the 14-day
#     threshold rotates exactly that token and keeps the others;
#  3. pbs-rotate with ROTATE_FORCE=1 rotates all three;
#  after each rotation: the old secret is refused (401), pbs-keys.sh moves the new one into the
#  Keychain and rewrites the hosts' storage passwords, the new secret authenticates (200), the
#  storages are active on both hosts, ACLs are unchanged, the new expiry is about 89 days.
# Secrets stay in this process's memory (Keychain -> python -> curl stdin). Talks to pbs-b over
# wg-oob (operator -> 10.90.252.20:8007, allowed by msp_oob and pbs-b's guest firewall).
# Writes evidence/pbs-rotation-<timestamp>.json (local, gitignored). Bash 3.2.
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
out="evidence/pbs-rotation-$stamp.json"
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
pause() { python3 -I -c 'import sys, time; time.sleep(float(sys.argv[1]))' "$1"; }
pbs() { # script -> stdout (root on pbs-b through pve-site-b's admin key)
  local s="sudo -n "; [ "${SITE_B_SSH%@*}" = root ] && s=""
  ssh -o BatchMode=yes "$SITE_B_SSH" "${s}ssh -i /root/cloud-ref/hostplane/id_ed25519 -o BatchMode=yes -o UserKnownHostsFile=/root/cloud-ref/hostplane/known_hosts ops@10.90.252.20 'sudo -n bash -s'" <<<"$1" 2>/dev/null
}
pq() { # PromQL on obs-core-b -> "labels value" lines
  on obs-core-b "curl -fsG http://127.0.0.1:9090/api/v1/query --data-urlencode 'query=$1' | python3 -c 'import json,sys; [print(\",\".join(\"%s=%s\" % kv for kv in sorted(r[\"metric\"].items())), r[\"value\"][1]) for r in json.load(sys.stdin)[\"data\"][\"result\"]]'"
}
TOKENS="site-a:tenant-a site-a:tenant-b site-b:tenant-a site-b:tenant-b"
code() { # site tenant [secret-from-var] -> HTTP status of an authenticated API call with that secret
  local site=$1 t=$2
  { if [ -n "${3:-}" ]; then printf '%s' "$3"; else security find-generic-password -s cloud-ref-pbs -a "$site/$t" -w 2>/dev/null; fi; } \
    | CR_TOK="cloudref-$site@pbs!$t" python3 -I -c '
import os, sys
s = sys.stdin.read().strip()
print("header = \"Authorization: PBSAPIToken=%s:%s\"" % (os.environ["CR_TOK"], s))' \
    | curl -sk -o /dev/null -m 10 -w '%{http_code}' -K - https://10.90.252.20:8007/api2/json/admin/datastore
}
expiry_days() { # site tenant -> whole days left on pbs-b
  pbs "proxmox-backup-manager user list-tokens cloudref-$1@pbs --output-format json | python3 -c 'import json,sys,time; print(next(int((t.get(\"expire\", 0) - time.time()) // 86400) for t in json.load(sys.stdin) if t[\"tokenid\"] == sys.argv[1]))' 'cloudref-$1@pbs!$2'"
}
acls() { pbs "proxmox-backup-manager acl list --output-format json | python3 -c 'import json,sys; print(sorted((a[\"ugid\"], a[\"path\"], a[\"roleid\"]) for a in json.load(sys.stdin) if a[\"ugid\"].startswith(\"cloudref-\")))'"; }
storages_active() { # site -> "pbs-x=active ..." on that site's host
  local t; t=$([ "$1" = site-a ] && echo "$SITE_A_SSH" || echo "$SITE_B_SSH")
  local s="sudo -n "; [ "${t%@*}" = root ] && s=""
  ssh -o BatchMode=yes "$t" "${s}pvesm status 2>/dev/null | awk '\$1 ~ /^pbs-/ {print \$1 \"=\" \$3}' | sort | tr '\n' ' '" 2>/dev/null | sed 's/ $//'
}
rotate_and_deliver() { # label env -> runs pbs-rotate with env, then pbs-keys.sh for both sites
  local label=$1 envs=$2 site t
  echo "--> pbs-rotate ($label)"
  # The old secrets go into old_<site>_<tenant> variables, read back by name below.
  # shellcheck disable=SC2034
  for pair in $TOKENS; do site=${pair%:*}; t=${pair#*:}; eval "old_${site//-/_}_${t//-/_}=\$(security find-generic-password -s cloud-ref-pbs -a $site/$t -w 2>/dev/null)"; done
  env $envs "$repo/lab/push-stage.sh" site-b pbs-rotate 2>&1 | grep -E '^\[(OK|INFO|FAIL)\]' | sed 's/^/    /'
}

echo "==> 1. Expiry and authentication now"
record "no_token_without_expiry" "" "$(pq 'cloud_ref_token_expiry_timestamp_seconds{kind="pbs"} == 0')"
for pair in $TOKENS; do record "auth.${pair}.ok_before" 200 "$(code ${pair%:*} ${pair#*:})"; done
acl_before=$(acls)

echo "==> 2. Tenant B's token expires in 2 days"
pbs "proxmox-backup-debug api set '/access/users/cloudref-site-a@pbs/token/tenant-b' --expire \$(( \$(date +%s) + 2 * 86400 ))" >/dev/null
pbs "systemctl start cloud-ref-hp-metrics.service" >/dev/null
i=0; st=""
while [ $i -lt 18 ]; do
  st=$(pq 'ALERTS{alertname="TokenExpiring", token="cloudref-site-a@pbs!tenant-b"}' | sed -n 's/.*alertstate=\([a-z]*\).*/\1/p' | head -1)
  [ -n "$st" ] && break; pause 10; i=$((i + 1))
done
record "expiring.alert_matches_tenant_b" yes "$([ -n "$st" ] && echo yes || echo no)"
record "expiring.only_tenant_b" 1 "$(pq 'count(ALERTS{alertname="TokenExpiring"})' | awk '{print $NF}')"
rotate_and_deliver "threshold 14 days" ""
# shellcheck disable=SC2154 # old_* are set by name in rotate_and_deliver
record "due.tenant_b_old_secret_refused" 401 "$(code site-a tenant-b "$old_site_a_tenant_b")"
record "due.tenant_a_secret_still_valid" 200 "$(code site-a tenant-a)"
echo "--> pbs-keys.sh site-a"
"$repo/lab/workstation/pbs-keys.sh" site-a >/dev/null 2>&1; record "due.pbs_keys_site_a" 0 "$?"
record "due.tenant_b_new_secret_ok" 200 "$(code site-a tenant-b)"
record "due.tenant_b_fresh_expiry" yes "$(d=$(expiry_days site-a tenant-b); [ "${d:-0}" -ge 85 ] && echo yes || echo "no ($d)")"
# shellcheck disable=SC2154 # old_* are set by name in rotate_and_deliver
record "due.others_kept" "yes yes" "$(echo "$( [ "$(security find-generic-password -s cloud-ref-pbs -a site-a/tenant-a -w)" = "$old_site_a_tenant_a" ] && echo yes || echo no) $( [ "$(security find-generic-password -s cloud-ref-pbs -a site-b/tenant-a -w)" = "$old_site_b_tenant_a" ] && echo yes || echo no)")"
record "due.storages_site_a_active" "pbs-tenant-a=active pbs-tenant-b=active" "$(storages_active site-a)"

echo "==> 3. Forced rotation of all three"
rotate_and_deliver "ROTATE_FORCE=1" "ROTATE_FORCE=1"
for pair in $TOKENS; do v=old_${pair%:*}_${pair#*:}; v=${v//-/_}; o=${!v}; record "force.${pair}.old_refused" 401 "$(code ${pair%:*} ${pair#*:} "$o")"; done
echo "--> pbs-keys.sh site-a, site-b"
"$repo/lab/workstation/pbs-keys.sh" site-a >/dev/null 2>&1; record "force.pbs_keys_site_a" 0 "$?"
"$repo/lab/workstation/pbs-keys.sh" site-b >/dev/null 2>&1; record "force.pbs_keys_site_b" 0 "$?"
for pair in $TOKENS; do
  record "force.${pair}.new_ok" 200 "$(code ${pair%:*} ${pair#*:})"
  record "force.${pair}.fresh_expiry" yes "$(d=$(expiry_days ${pair%:*} ${pair#*:}); [ "${d:-0}" -ge 85 ] && echo yes || echo "no ($d)")"
done
record "force.storages_site_a_active" "pbs-tenant-a=active pbs-tenant-b=active" "$(storages_active site-a)"
record "force.storages_site_b_active" "pbs-tenant-a=active pbs-tenant-b=active" "$(storages_active site-b)"
record "force.acls_unchanged" "$acl_before" "$(acls)"
record "force.no_secret_left_on_host" 0 "$(s="sudo -n "; [ "${SITE_B_SSH%@*}" = root ] && s=""; ssh -o BatchMode=yes "$SITE_B_SSH" "${s}ls /root/cloud-ref/pbs/ 2>/dev/null | grep -c 'site-.*\.secret'")"
pbs "systemctl start cloud-ref-hp-metrics.service" >/dev/null
i=0; st=x
while [ $i -lt 24 ]; do st=$(pq 'ALERTS{alertname=~"Token.*"}'); [ -z "$st" ] && break; pause 10; i=$((i + 1)); done
record "alerts.cleared" "" "$st"

printf '{"test":"pbs-rotation","timestamp":"%s","notes":"%s","checks":[%s],"pass":%s}\n' "$ts" "$(json_escape "${notes# }")" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
