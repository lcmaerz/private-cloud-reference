#!/usr/bin/env bash
# install-schedule.sh: set up the scheduled evidence runner (card evidence-runner).
#
#   lab/evidence/install-schedule.sh             key, archive store, LaunchAgents
#   lab/evidence/install-schedule.sh --remove    unload and delete the LaunchAgents
#
#  - evidence key ~/.ssh/cloud-ref-evidence (signs every run bundle; ssh-keygen -Y);
#  - audit-sink-b: /var/lib/cloud-ref/evidence (root 0750) with the key's public part as the only
#    allowed signer (the runner never changes it), reached through pve-site-b's host-plane key;
#  - LaunchAgents cloud-ref.evidence.daily (04:30) and cloud-ref.evidence.weekly (Sunday 05:30):
#    launchd runs a missed job when the Mac wakes; output in ~/Library/Logs/cloud-ref-evidence.log;
#  - LaunchAgent cloud-ref.ingress-renew (daily 03:15, dmz-ingress): lab/workstation/ingress-certs.sh
#    renews public certificates below 30 days left; ~/Library/Logs/cloud-ref-ingress.log.
# Bash 3.2.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
la="$HOME/Library/LaunchAgents"
uid=$(id -u)

if [ "${1:-}" = --remove ]; then
  for c in evidence.daily evidence.weekly ingress-renew; do
    launchctl bootout "gui/$uid/cloud-ref.$c" 2>/dev/null || true
    rm -f "$la/cloud-ref.$c.plist"
  done
  echo "==> LaunchAgents removed"; exit 0
fi

set -a
# shellcheck source=/dev/null
. "$repo/.env"
set +a
k="$HOME/.ssh/cloud-ref-evidence"
[ -s "$k" ] || { ssh-keygen -q -t ed25519 -N '' -C "cloud-ref evidence runner" -f "$k"; echo "created $k"; }

s="sudo -n "; [ "${SITE_B_SSH%@*}" = root ] && s=""
r=$( { printf "P='%s'\n" "$(cut -d' ' -f1,2 "$k.pub")"; cat <<'EOF'
set -eu
d=/var/lib/cloud-ref/evidence
install -d -m 0750 -o root -g root "$d"
printf 'evidence-runner namespaces="cloud-ref-evidence" %s\n' "$P" > "$d/signers.new"
chmod 0444 "$d/signers.new"; mv -f "$d/signers.new" "$d/signers"
touch "$d/manifest"; chmod 0640 "$d/manifest"
echo "store ok, $(wc -l < "$d/manifest") runs in the manifest"
EOF
} | ssh -o BatchMode=yes "$SITE_B_SSH" "${s}ssh -i /root/cloud-ref/hostplane/id_ed25519 -o BatchMode=yes -o UserKnownHostsFile=/root/cloud-ref/hostplane/known_hosts ops@10.90.252.21 'sudo -n bash -s'" 2>/dev/null | tail -1)
echo "==> audit-sink-b: ${r:-no answer}"
[ "${r#store ok}" != "$r" ] || exit 1

mkdir -p "$la" "$HOME/Library/Logs"
for c in daily weekly; do
  if [ $c = daily ]; then when='<dict><key>Hour</key><integer>4</integer><key>Minute</key><integer>30</integer></dict>'
  else when='<dict><key>Weekday</key><integer>0</integer><key>Hour</key><integer>5</integer><key>Minute</key><integer>30</integer></dict>'; fi
  cat > "$la/cloud-ref.evidence.$c.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>cloud-ref.evidence.$c</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$repo/lab/evidence/run.sh</string><string>$c</string></array>
  <key>WorkingDirectory</key><string>$repo</string>
  <key>StartCalendarInterval</key>$when
  <key>StandardOutPath</key><string>$HOME/Library/Logs/cloud-ref-evidence.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/cloud-ref-evidence.log</string>
  <key>ProcessType</key><string>Background</string>
</dict>
</plist>
PLIST
  plutil -lint -s "$la/cloud-ref.evidence.$c.plist"
  launchctl bootout "gui/$uid/cloud-ref.evidence.$c" 2>/dev/null || true
  launchctl bootstrap "gui/$uid" "$la/cloud-ref.evidence.$c.plist"
  echo "==> LaunchAgent cloud-ref.evidence.$c loaded"
done
cat > "$la/cloud-ref.ingress-renew.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>cloud-ref.ingress-renew</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$repo/lab/workstation/ingress-certs.sh</string></array>
  <key>WorkingDirectory</key><string>$repo</string>
  <key>StartCalendarInterval</key><dict><key>Hour</key><integer>3</integer><key>Minute</key><integer>15</integer></dict>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/cloud-ref-ingress.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/cloud-ref-ingress.log</string>
  <key>ProcessType</key><string>Background</string>
</dict>
</plist>
PLIST
plutil -lint -s "$la/cloud-ref.ingress-renew.plist"
launchctl bootout "gui/$uid/cloud-ref.ingress-renew" 2>/dev/null || true
launchctl bootstrap "gui/$uid" "$la/cloud-ref.ingress-renew.plist"
echo "==> LaunchAgent cloud-ref.ingress-renew loaded"
launchctl print "gui/$uid/cloud-ref.evidence.daily" | grep -E 'state|path =' | head -3
