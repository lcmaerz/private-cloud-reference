#!/usr/bin/env bash
# ntfy-topic.sh: the secret ntfy.sh topic Alertmanager pages to (card alert-paging).
#
#   lab/workstation/ntfy-topic.sh            create the topic in the Keychain if missing
#   lab/workstation/ntfy-topic.sh --copy     copy its subscribe URL to the clipboard
#
# ntfy.sh topics have no password: whoever knows the name can read and publish. So the name is
# random (cloud-ref- plus 32 characters), generated here, kept in the login Keychain
# (cloud-ref-ntfy / topic) through `security -i` on stdin, never in argv and never on screen.
# Only obs-core-b gets it (obs.yml, root 0600, handed to the pager sink as a systemd
# credential). Subscribe in the ntfy app with the copied URL. Bash 3.2.
set -eu

service=cloud-ref-ntfy
account=topic

if ! security find-generic-password -s "$service" -a "$account" >/dev/null 2>&1; then
  CR_SVC="$service" CR_ACC="$account" python3 -I -c '
import os, secrets, string, subprocess, sys
alphabet = string.ascii_lowercase + string.digits
topic = "cloud-ref-" + "".join(secrets.choice(alphabet) for _ in range(32))
svc, acc = os.environ["CR_SVC"], os.environ["CR_ACC"]
cmd = "add-generic-password -U -s %s -a \"%s\" -l \"cloud-ref ntfy topic\" -w \"%s\"\n" % (svc, acc, topic)
subprocess.run(["security", "-i"], input=cmd, capture_output=True, text=True)
back = subprocess.run(["security", "find-generic-password", "-s", svc, "-a", acc, "-w"], capture_output=True, text=True).stdout.strip()
sys.exit(0 if back == topic else "Keychain read-back failed")'
  echo "==> created a new topic in the Keychain ($service / $account)"
else
  echo "==> topic already in the Keychain ($service / $account)"
fi

if [ "${1:-}" = --copy ]; then
  printf 'https://ntfy.sh/%s' "$(security find-generic-password -s "$service" -a "$account" -w)" | pbcopy
  echo "==> subscribe URL copied to the clipboard: ntfy app -> Subscribe to topic -> paste"
fi
