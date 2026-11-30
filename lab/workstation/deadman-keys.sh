#!/usr/bin/env bash
# deadman-keys.sh: store the dead-man monitor's secrets in the login Keychain (card obs-metrics).
#
#   lab/workstation/deadman-keys.sh                 all checks and the API key
#   lab/workstation/deadman-keys.sh <account>...    only these (e.g. paging)
#
# Asks (hidden input) for the Healthchecks.io ping URLs (site-a-alive, site-a-to-b,
# site-b-alive; paging: card paging-health; evidence: card evidence-runner) and the project's
# read-only API key, and stores
# each in the Keychain (service cloud-ref-deadman) through `security -i` on stdin: never in argv, never on screen. Each site only ever receives its own ping URLs
# (obs.yml reads them from the Keychain); the read-only key stays on the workstation (V-04
# reads check states with it). Verifies the read-back and that the API key lists exactly the
# expected checks. Read one back:  security find-generic-password -s cloud-ref-deadman -a <account> -w
# Bash 3.2.
set -eu

service=cloud-ref-deadman
accounts="site-a-alive site-a-to-b site-b-alive paging evidence api-readonly"
[ $# -gt 0 ] && accounts="$*"

store() { # account value(env CR_VAL) -> 0 if read back identically
  CR_ACC="$1" CR_SVC="$service" python3 -I - <<'PY'
import os, subprocess, sys
acc, svc, val = os.environ["CR_ACC"], os.environ["CR_SVC"], os.environ["CR_VAL"]
cmd = 'add-generic-password -U -s %s -a "%s" -l "cloud-ref dead-man %s" -w "%s"\n' % (svc, acc, acc, val)
subprocess.run(["security", "-i"], input=cmd, capture_output=True, text=True)
back = subprocess.run(["security", "find-generic-password", "-s", svc, "-a", acc, "-w"],
                      capture_output=True, text=True).stdout.strip()
sys.exit(0 if back == val else 1)
PY
}

for acc in $accounts; do
  case "$acc" in
    api-readonly) prompt="read-only API key of the project" ;;
    *) prompt="ping URL of check cloud-ref-$acc (https://hc-ping.com/<uuid>)" ;;
  esac
  printf '%s: ' "$prompt"
  IFS= read -r -s val
  echo
  case "$acc" in
    api-readonly)
      if ! printf '%s' "$val" | grep -Eq '^[A-Za-z0-9_-]{32}$'; then echo "  not a 32-character API key, skipped"; continue; fi ;;
    *)
      if ! printf '%s' "$val" | grep -Eq '^https://hc-ping\.com/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'; then
        echo "  not an hc-ping.com UUID URL, skipped"; continue
      fi ;;
  esac
  if CR_VAL="$val" store "$acc"; then echo "  stored $service / $acc"; else echo "  Keychain read-back FAILED for $acc"; exit 1; fi
  val=""
done

# The read-only key must list exactly the five checks (evidence: card evidence-runner).
names=$(security find-generic-password -s "$service" -a api-readonly -w 2>/dev/null | python3 -I -c '
import json, sys, urllib.request
key = sys.stdin.read().strip()
req = urllib.request.Request("https://healthchecks.io/api/v3/checks/", headers={"X-Api-Key": key})
with urllib.request.urlopen(req, timeout=20) as r:
    print(" ".join(sorted(c["name"] for c in json.load(r)["checks"])))' 2>/dev/null || true)
want="cloud-ref-evidence cloud-ref-paging cloud-ref-site-a-alive cloud-ref-site-a-to-b cloud-ref-site-b-alive"
if [ "$names" = "$want" ]; then echo "==> API key lists: $names"; exit 0; fi
echo "==> API check FAILED: expected '$want', got '${names:-no answer}'"
exit 1
