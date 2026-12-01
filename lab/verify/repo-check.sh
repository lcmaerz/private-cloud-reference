#!/usr/bin/env bash
# repo-check.sh: Site A package mirror (card repo-split, R-02) and the dnf half of V-06.
#
#   lab/verify/repo-check.sh
#
# repo-sync-a:  snapshot + staging/prod; every package carries a valid signature and sits in its
#               signer's repository (almalinux, epel, grafana); all four repomd.xml signed by the mirror key; the private key exists only here;
#               HTTPS upstream works, plain HTTP does not, edge-gw-a counts the flow
# one-way:      repo-serve-a cannot reach repo-sync-a; the push key cannot run a command of its
#               own; a push with tampered metadata is refused and the live tree is unchanged
# repo-serve-a: no internet; serves GET only, no directory listing
# clients:      the mirror is their only repository; metadata verifies (repo_gpgcheck) and a
#               package installs from it (gpgcheck); no internet; freshness fresh at 9 days and
#               stale (journal warning) at a threshold of 0 (drill)
# Writes evidence/repo-<timestamp>.json (local, gitignored). Bash 3.2.
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
cd "$repo" || exit 1
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p evidence
out="evidence/repo-$stamp.json"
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
on() { # inventory host, script -> stdout (root)
  ansible "$1" -b -m ansible.builtin.shell -a "$2" -o </dev/null 2>/dev/null \
    | sed -n 's/^[^|]* | [A-Z]* | rc=[0-9]* | (stdout) //p' | sed 's/\\n/\n/g'
}

echo "==> package mirror check (Site A)"

# --- repo-sync-a --------------------------------------------------------------------------
s=$(on repo-sync-a 'R=/srv/repo; export GNUPGHOME=/var/lib/cloud-ref-repo/gnupg
echo staging=$(readlink $R/staging | sed "s|snapshots/||"); echo prod=$(readlink $R/prod | sed "s|snapshots/||")
d=$R/$(readlink $R/prod)
echo pkgs=$(ls $d/almalinux/Packages/*.rpm | wc -l)
echo unsigned=$(rpmkeys --checksig $d/almalinux/Packages/*.rpm $d/epel/Packages/*.rpm $d/grafana/Packages/*.rpm 2>&1 | grep -vc ": digests signatures OK$")
echo misfiled=$(for r in almalinux epel grafana; do for f in $d/$r/Packages/*.rpm; do k=$(rpm -qp --qf "%{RSAHEADER:pgpsig}" $f 2>/dev/null | sed -n "s/.*Key ID \([0-9a-f]*\).*/\1/p"); [ "$(awk -v k=$k "\$1==k{print \$2}" /etc/cloud-ref-repo/keys.txt)" = $r ] || echo $f; done; done | wc -l)
echo meta_signed=$(for r in almalinux epel grafana extras; do gpg --batch --verify $d/$r/repodata/repomd.xml.asc $d/$r/repodata/repomd.xml >/dev/null 2>&1 && echo ok; done | grep -c ok)
echo secret_keys=$(gpg --batch --list-secret-keys --with-colons 2>/dev/null | grep -c "^sec")
echo timer=$(systemctl is-active cloud-ref-repo-sync.timer)
echo https=$(curl -s -m10 -o /dev/null -w %{http_code} https://repo.almalinux.org/almalinux/10/BaseOS/x86_64/os/repodata/repomd.xml)
echo http=$(curl -s -m6 -o /dev/null -w %{http_code} http://repo.almalinux.org/ || true)')
# Staging is today's snapshot once the 03:00 sync ran; before 04:00 UTC yesterday's still counts.
st=$(val "$s" staging); today=$(date -u +%F); yday=$(date -u -v-1d +%F)
ok="no ($st)"; [ "$st" = "$today" ] && ok=yes
[ "$st" = "$yday" ] && [ "$(date -u +%H)" -lt 4 ] && ok=yes
record sync.snapshot_staging_current yes "$ok"
record sync.prod_set yes "$([ -n "$(val "$s" prod)" ] && echo yes || echo no)"
record sync.packages_present yes "$([ "$(val "$s" pkgs)" -gt 100 ] 2>/dev/null && echo yes || echo "no ($(val "$s" pkgs))")"
record sync.all_packages_signed 0 "$(val "$s" unsigned)"
record sync.each_package_in_its_signers_repo 0 "$(val "$s" misfiled)"
record sync.repomd_signed_all_repos 4 "$(val "$s" meta_signed)"
record sync.mirror_secret_key_here 1 "$(val "$s" secret_keys)"
record sync.daily_timer active "$(val "$s" timer)"
record sync.upstream_https 200 "$(val "$s" https)"
record sync.upstream_http_blocked 000 "$(val "$s" http)"
c=$(on edge-gw-a 'nft list counter inet msp-edge repo_sync_wan | sed -n "s/.*packets \([0-9]*\).*/\1/p"')
record gw.repo_sync_wan_counted yes "$([ "${c:-0}" -gt 0 ] 2>/dev/null && echo yes || echo "no (${c:-?})")"

# --- one-way push --------------------------------------------------------------------------
v=$(on repo-serve-a 'echo to_sync_22=$(timeout 4 bash -c "</dev/tcp/10.90.101.13/22" 2>/dev/null && echo open || echo blocked)
a=$(find / -xdev -path /proc -prune -o \( -name "private-keys-v1.d" -o -name "secring.gpg" \) -print 2>/dev/null | grep -c .); echo secret_keys=$a
echo live=$(readlink /srv/repo/live)')
record oneway.serve_cannot_reach_sync blocked "$(val "$v" to_sync_22)"
record oneway.no_mirror_private_key_on_serve 0 "$(val "$v" secret_keys | head -1)"
live0=$(val "$v" live)
p=$(on repo-sync-a 'k="-i /var/lib/cloud-ref-repo/push_ed25519 -o BatchMode=yes -o UserKnownHostsFile=/var/lib/cloud-ref-repo/known_hosts"
echo own_command=$(ssh $k repopush@10.90.101.11 id </dev/null 2>&1 | grep -c "uid=")
t=$(mktemp -d); cp -a /srv/repo/snapshots /srv/repo/staging /srv/repo/prod $t/
m=$(ls -1d $t/snapshots/*/almalinux/repodata/repomd.xml | tail -1); echo "<!-- tampered -->" >> $m
echo tampered_push=$(tar -C $t -cf - snapshots staging prod | ssh $k repopush@10.90.101.11 >/dev/null 2>&1 && echo accepted || echo refused)
rm -rf $t')
record oneway.push_key_cannot_run_commands 0 "$(val "$p" own_command)"
record oneway.tampered_push_refused refused "$(val "$p" tampered_push)"
record oneway.live_tree_unchanged "$live0" "$(val "$(on repo-serve-a 'echo live=$(readlink /srv/repo/live)')" live)"

# --- repo-serve-a ---------------------------------------------------------------------------
w=$(on repo-serve-a 'echo internet=$(curl -s -m5 -o /dev/null https://1.1.1.1 && echo open || echo blocked)
echo get=$(curl -s -o /dev/null -w %{http_code} http://10.90.101.11/prod/almalinux/repodata/repomd.xml)
echo post=$(curl -s -o /dev/null -w %{http_code} -X POST http://10.90.101.11/prod/almalinux/repodata/repomd.xml)
echo listing=$(curl -s -o /dev/null -w %{http_code} http://10.90.101.11/prod/almalinux/)')
record serve.no_internet blocked "$(val "$w" internet)"
record serve.get_metadata 200 "$(val "$w" get)"
record serve.post_refused 403 "$(val "$w" post)"
record serve.no_directory_listing yes "$(case "$(val "$w" listing)" in (403|404) echo yes ;; (*) echo "no ($(val "$w" listing))" ;; esac)"

# --- clients --------------------------------------------------------------------------------
# The download proves the mirror serves packages: reinstall --downloadonly where nginx is installed
# already (tenants since dmz-ingress), install --downloadonly elsewhere.
for h in tenant-a-app-01 ca-a; do
  r=$(on $h 'echo repos=$(dnf -q repolist --enabled 2>/dev/null | tail -n +2 | awk "{print \$1}" | sort | xargs)
echo makecache=$(dnf -y -q --refresh makecache >/dev/null 2>&1 && echo ok || echo fail)
echo install=$( { dnf -y -q reinstall --downloadonly --destdir /tmp/cr-repo-dl nginx || dnf -y -q install --downloadonly --destdir /tmp/cr-repo-dl nginx; } >/dev/null 2>&1; ls /tmp/cr-repo-dl/nginx-[0-9]*.rpm >/dev/null 2>&1 && echo ok || echo fail); rm -rf /tmp/cr-repo-dl
echo internet=$(curl -s -m5 -o /dev/null https://repo.almalinux.org && echo open || echo blocked)
echo fresh=$(/usr/local/sbin/cloud-ref-repo-freshness | grep -c "state=fresh")
since=$(date "+%Y-%m-%d %H:%M:%S")
echo stale=$(CLOUD_REF_REPO_MAX_AGE=0 /usr/local/sbin/cloud-ref-repo-freshness | grep -c "state=stale")
sleep 1; echo stale_logged=$(journalctl -q -t cloud-ref-repo-freshness -p warning --since "$since" | grep -c stale)
echo timer=$(systemctl is-active cloud-ref-repo-freshness.timer)')
  record "$h.only_mirror_repos" "cloud-ref-almalinux cloud-ref-epel cloud-ref-extras cloud-ref-grafana" "$(val "$r" repos)"
  record "$h.metadata_verifies" ok "$(val "$r" makecache)"
  record "$h.package_from_mirror" ok "$(val "$r" install)"
  record "$h.no_internet" blocked "$(val "$r" internet)"
  record "$h.freshness_fresh_at_9d" 4 "$(val "$r" fresh)"
  record "$h.freshness_stale_drill" 4 "$(val "$r" stale)"
  record "$h.stale_logged" 4 "$(val "$r" stale_logged)"
  record "$h.freshness_timer" active "$(val "$r" timer)"
done

printf '{"test":"repo","timestamp":"%s","checks":[%s],"pass":%s}\n' "$ts" "$checks" "$all_pass" > "$out"
echo "    evidence: $repo/$out"
if [ "$all_pass" = true ]; then echo "==> PASS"; exit 0; fi
echo "==> FAIL"
exit 1
