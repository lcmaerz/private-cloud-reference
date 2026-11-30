#!/usr/bin/env bash
# ntfy-poll.sh: messages on the paging topic since <epoch>, one JSON object per line (card
# ntfy-selfhost). Reads the self-hosted ntfy over the operator's tailnet (NTFY_SSH's host,
# :2586) as the read-only user phone; the password goes to curl on stdin, never in argv.
#   lab/verify/ntfy-poll.sh <since-epoch>
# Bash 3.2.
set -u
here=$(cd "$(dirname "$0")" && pwd)
box=$(sed -n 's/^NTFY_SSH=//p' "$here/../../.env" | sed 's/.*@//')
security find-generic-password -s cloud-ref-ntfy -a phone-password -w 2>/dev/null \
  | python3 -I -c 'import sys; print("user = \"phone:%s\"\nurl = \"http://%s:2586/cloud-ref-alerts/json?poll=1&since=%s\"" % (sys.stdin.read().strip(), sys.argv[1], sys.argv[2]))' "$box" "${1:?since}" \
  | curl -fsS -m 20 -K - 2>/dev/null
