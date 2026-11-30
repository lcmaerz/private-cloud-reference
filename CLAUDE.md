# CLAUDE.md: RFC-001 Sovereign Multi-Site Private Cloud (private-cloud-reference)

Handoff for a new Claude Code session. It covers what the project is, every decision made in
review so far, what is built, and what comes next. **The authoritative design is
[`docs/rfc-001.md`](docs/rfc-001.md) (Rev 1.3).** This file is the working handoff: when the two
disagree, the RFC wins and this file gets fixed. Real hostnames, addresses and keys are
**not** in this file (NG-04); they live in the gitignored `.env`.

---

## 1. Working agreements

- The operator is a senior DevOps engineer / cloud architect. Be direct and concrete.
- **Don't over-hedge.** Flag concrete defects and decisions; skip speculative risk lists unless asked.
- **NG-04:** no real hostnames, public IPs, storage pool names or secrets in Git. Use `.env`
  (gitignored) with a committed `.env.example`. Filled-in router/workstation configs are gitignored.
- **INV-06:** never accept `systemctl is-active` or Ansible `changed=0` as proof. Every control
  gets an active check that writes evidence JSON to `evidence/` (local, gitignored: not committed).
- Host stages: idempotent, run as root on the PVE host, started from the workstation via
  `lab/push-stage.sh`, and they verify actual state (e.g. `wg show`), not unit state.
- Workstation scripts must run on stock macOS: **bash 3.2** (no `[[`, assoc arrays, `${x,,}`).
- All shell is `shellcheck`-clean.
- Keys are generated where they're used; private keys never leave their machine and never
  touch Tofu state.
- Keep the Kanban board (section 11) in sync when work moves.

## 2. Environment

| Item | Value |
| --- | --- |
| Operator workstation | macOS, Apple silicon, Homebrew, WireGuard app (key in keychain) |
| Existing access path | Tailscale SSH to both PVE hosts (`SITE_A_SSH`, `SITE_B_SSH` in `.env`) |
| Site A host login | non-root user with `sudo` |
| Site B host login | `root` |
| Hypervisor | Proxmox VE 9.3.x, standalone hosts (not clustered), Debian 13 base |
| Site A/B mapping | Spike assumption: the host in `SITE_A_SSH` is Site A (`.1`), `SITE_B_SSH` is Site B (`.2`). Swap in `.env` if needed. |
| Home router | MikroTik (RouterOS 7), PPPoE uplink with static IPv4. The host behind it needs a `udp/51821` forward + hairpin. |

**Open:** confirm which host sits behind the MikroTik; whether the other (hosted) host has a
provider firewall in front of it.

---

## 3. Project in one paragraph

A clean-room reference architecture for a **boutique regulated European MSP** (50–500 VMs,
2–20 tenants) moving off VMware: Proxmox VE + PBS, AlmaLinux 10 guests, OpenTofu + Ansible,
plain WireGuard, nftables, step-ca, Grafana Alloy. Two shared-nothing sites. Classification:
**"Lab substrate, production patterns"**: 1 host per site in the lab, 3 nodes per site in
production. Regulatory alignment: FINMA 2018/3 and 2023/1, EU DORA (Art. 11, 12, 16, 25, 28, 30),
ISO/IEC 27001:2022. Commercial differentiator: **policy-as-data → continuous control-evidence
pipeline** (executable drills producing timestamped evidence), compared against a
conventional manual 3-node PVE + PBS + OPNsense/VyOS + Grafana stack, not just VCF.
Operating model: **fully managed MSP**; tenants get no SSH, hypervisor or VPN access.

Versioning: architecture = `RFC-001 Rev 1.3` (`docs/rfc-001.md`); code milestones = `v0.1` (Sprint 1–2
baseline) and `v0.2` (V-08 restore drill, DMZ ingress, scheduled evidence runner).
Everything in v0.1 is **Designed**, not implemented, until its tests pass.

---

## 4. Invariants, non-goals, assumptions

**Invariants**
- **INV-01 Shared-nothing sites.** No Corosync/Pacemaker/sync replication across the WAN.
  Production runs local 3-node clusters per site.
- **INV-02 Bounded blast radius** (renamed from "zero"). Scoped to **guest provisioning
  (OpenTofu)**: `privsep=1` tokens under the PVE 9.3 datacenter token policy (expiry required,
  max 90 d), pool + per-tenant VNet ACLs, HTTPS API only, **no host SSH, no `Sys.*`**.
  Host configuration is a separate **host-admin control plane** (`bootstrap-pve-host.sh`, root),
  never shared with OpenTofu.
- **INV-03 IaC/CM seam.** OpenTofu: substrate, network attachment, encrypted state.
  Ansible: OS config, firewall/routing, PKI, telemetry, verification. No `local-exec`, no static
  `hosts.ini` (dynamic inventory from a Tofu JSON contract).
- **INV-04 Zero third-party control planes.** Plain in-kernel WireGuard on all three planes.
  `tailscaled` on the hosts is removed/blocked from `:8006` once `wg-oob` is proven.
- **INV-05 Zero direct workload egress, defense in depth.** Enforced independently by
  `edge-gw-*` nftables and PVE's per-VM `proxmox-firewall` (nftables backend).
- **INV-06 Active over passive verification.** See working agreements.

**Non-goals:** NG-01 zero-RPO active-active; NG-02 tenant portal/billing; NG-03 bare-metal K8s;
NG-04 repo hygiene (above); NG-05 graduation to OpenStack/hyperscaler is triggered by demand for
self-service VPC/IAM APIs, not VM count (OS-layer roles carry over; routing/isolation roles get rewritten).

**Assumptions:** ASM-01 hosts support `x86-64-v3` (else AlmaLinux `x86_64_v2` image, CPU
`x86-64-v2-AES`). ASM-02 static public IPv4 at both sites, two UDP ports per site, both set in
`.env`: guest `wg0` (`SITE_*_WG0_PORT`, default 51820; Site B lab 51822) and host `wg-oob`
(`SITE_*_WG_OOB_PORT`, default 51821). **Never hardcode either port.** ASM-03 lab 1 host/site. ASM-04 datastore content types. ASM-05 WAN
bandwidth > telemetry rate (50–200 KB/s). ASM-06 single-workstation key-person risk (accepted
in lab). ASM-08 the lab hosts carry the operator's own Tailscale (tailnet membership +
`tailscale serve` for the UI) and non-kit guests; Site A's host forwarding serves mailcow (F-18);
accepted lab deviation from INV-04 and "`vmbr0` never forwards", outside the kit. ASM-07 same-jurisdiction sites for C3/C4 data by default.

---

## 5. Network design

### Planes
| Plane | Interface | Range / port | Members |
| --- | --- | --- | --- |
| 1: hypervisor OOB | `wg-oob` on the PVE hosts | `10.90.253.0/24`, `udp/51821` | `.1` pve-site-a, `.2` pve-site-b, `.10` operator |
| 1b: Site B host plane | `vmbr91` on pve-site-b | `10.90.252.0/24` | `.1` pve-site-b, `.20` pbs-b, `.21` audit-sink-b |
| 2+3: guest admin + inter-site | single `wg0` on `edge-gw-*` | `10.90.254.0/24`, `udp/51820` | `.1` edge-gw-a, `.2` edge-gw-b, `.10` operator; `.21`/`.22` PVE hosts (`wg-metrics`, scrape only) |

- Hosts accept `:8006`/`:22` **only from `10.90.253.10` on `wg-oob`**. Hosts never talk to each
  other's management stack. Exception (E-01): pve-site-a → `pbs-b:8007` and
  `audit-sink-b:19532`, routed by pve-site-b between `wg-oob` and `vmbr91`.
- `wg0` peer classes are separated by source-IP nftables rules on the edge gateways.

### IPAM: third octet = VLAN ID
VLAN IDs ≤ 251 (`252` vmbr91, `253` wg-oob, `254` wg0).

| VLAN / CIDR | Site | Hosts |
| --- | --- | --- |
| 101 `10.90.101.0/24` | A | `.1` edge-gw-a, `.10` alloy-gw-a, `.11` repo-serve-a, `.12` ca-a, `.13` repo-sync-a |
| 102 `10.90.102.0/24` | A | DMZ ingress: `.10` dmz-proxy-a |
| 110 `10.90.110.0/24` | A | Tenant A (C3): `.21` tenant-a-app-01, `.250` probe-a-110 |
| 120 `10.90.120.0/24` | A | Tenant B (C2): `.21` tenant-b-app-01 |
| 201 `10.90.201.0/24` | B | `.1` edge-gw-b, `.10` obs-core-b, `.12` ca-b |
| 202 `10.90.202.0/24` | B | DMZ ingress (DR): `.10` dmz-proxy-b |
| 210 `10.90.210.0/24` | B | Tenant A DR: `.21` tenant-a-dr-01 (8231, only after a failover restore) |
| 220 `10.90.220.0/24` | B | Tenant B DR: `.21` tenant-b-dr-01 (8241, only after a failover restore) |

`vmbr90`: VLAN-aware, no physical NIC, no host IP, IPv6 disabled. Internal DNS
`*.msp.internal` (and `*.svc.msp.internal` for DR aliases) served non-recursively by `edge-gw-*`.

### Edge gateways (`edge-gw-*`)
- `table inet` only; `rp_filter=1`; `net.ipv6.conf.all.forwarding=0`.
- Atomic `/etc/nftables/msp-edge.nft` starting with `flush ruleset` (a syntax error leaves the old ruleset).
- **Forward gate:** `ip_forward=0` at boot; a unit with `After=` + `BindsTo=nftables.service`
  sets it to 1 in `ExecStartPost` and back to 0 in `ExecStop`. (`Requires=` alone leaves
  forwarding on when nftables stops; on AlmaLinux stopping `nftables.service` flushes the ruleset.)
- **Manual flush (R-03):** a manual `nft flush ruleset` / `nft delete table` bypasses systemd.
  Closed by the flush watchdog (`cloud-ref-flush-watchdog.timer`, every 10 s): if `msp-edge`'s
  forward chain with policy drop is missing or the gate is down, it stops the gate, sets
  `ip_forward=0` and logs at `crit`. Window ≤ 10 s (measured 6.5 / 9 s), covered by the
  hypervisor firewall. Recovery: `systemctl restart nftables`.
- WAN egress drop set: `10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10`.
- Tenant pinning matches ingress subinterface (`iifname "eth1.110"`) plus source subnet.
- SSH input only from `iifname "wg0" ip saddr 10.90.254.10`. NTP via `chronyd` (NTS upstream).

### Hypervisor firewall (per-VM)
- `proxmox-firewall` nftables backend (GA in 9.3 but opt-in; guests need a restart after switching).
- Tenant VMs: `firewall=1`, `ipfilter=1`, `macfilter=1`. **VMs don't get auto-populated IP sets:**
  OpenTofu must create `ipfilter-net0` in the same apply, and the firewall-options resource must
  `depends_on` the IP set (or create the VM with `started = false`), else first boot has no network.
- Per the errata, `REJECT` degrades to `DROP` for guest traffic under the nftables backend; write `DROP`.

### Host firewall split (Rev 1.2.1)
PVE's own firewall owns everything addressed to a host and to host-plane VM NICs. `msp_oob`
owns only routing between `wg-oob` and `vmbr91` on pve-site-b.
Reason: with several nftables tables on one hook, `accept` only ends that chain; a `drop` in any
table is final. An accept in a custom table can't override proxmox-firewall's drop.

| Rule | Owner | Where | Host |
| --- | --- | --- | --- |
| `:8006`/`:22` only from `10.90.253.10` | PVE host firewall | `host.fw` rules on `wg-oob`; `cluster.fw` alias + IPSet = `127.0.0.1` so the interface-less built-in allows match nothing (Test 3) | both |
| `udp/51821` from WAN side | PVE host firewall | `host.fw` | both |
| apt cache `tcp/3142` + NTP `udp/123` from host-plane VMs | PVE host firewall | `host.fw` | B |
| pve-site-a → `pbs-b:8007`, `audit-sink-b:19532`; operator → `pbs-b:8007` | `msp_oob` forward | `/etc/msp/msp_oob.nft` | B |
| everything else in/out of `wg-oob`/`vmbr91` | `msp_oob` (log + drop) | same | B |
| per-VM allowlist + `ipfilter` | PVE guest firewall | `<vmid>.fw` | B |
| spoofed `10.90.253.10` on other interfaces | kernel `rp_filter=1` | sysctl | both |

```
# /etc/pve/firewall/cluster.fw (each standalone host)
[OPTIONS]
enable: 1

[ALIASES]
# Loopback only: proxmox-firewall's built-in accept-management rule is not bound to an
# interface, so the operator address here would be accepted from any interface (Test 3).
local_network 127.0.0.1

[IPSET management]
127.0.0.1
```
```
# /etc/pve/nodes/<node>/host.fw
[OPTIONS]
enable: 1
nftables: 1

[RULES]
IN ACCEPT -i vmbr0 -p udp -dport 51821
IN ACCEPT -i wg-oob -source 10.90.253.10 -p tcp -dport 8006
IN ACCEPT -i wg-oob -source 10.90.253.10 -p tcp -dport 22
# pve-site-b only:
IN ACCEPT -i vmbr91 -source 10.90.252.0/24 -p tcp -dport 3142
IN ACCEPT -i vmbr91 -source 10.90.252.0/24 -p udp -dport 123
```
```
# /etc/pve/firewall/<pbs-b vmid>.fw  (audit-sink-b: same shape, 10.90.252.21, port 19532)
[OPTIONS]
enable: 1
ipfilter: 1
policy_in: DROP

[IPSET ipfilter-net0]
10.90.252.20

[RULES]
IN ACCEPT -source 10.90.253.1 -p tcp -dport 8007
IN ACCEPT -source 10.90.252.1 -p tcp -dport 8007
IN ACCEPT -source 10.90.253.10 -p tcp -dport 8007
```
```
#!/usr/sbin/nft -f
# /etc/msp/msp_oob.nft (pve-site-b): loaded by msp-oob.service, NEVER by nftables.service
# (Debian's stock /etc/nftables.conf starts with `flush ruleset` and would wipe proxmox-firewall).
table inet msp_oob {}
delete table inet msp_oob

table inet msp_oob {
    chain forward {
        type filter hook forward priority filter + 10; policy accept;
        # policy accept + scoping: if br_netfilter pushes bridged guest frames through this
        # hook, a blanket drop would cut every guest on the host.
        iifname != { "wg-oob", "vmbr91" } oifname != { "wg-oob", "vmbr91" } accept
        ct state established,related accept
        ct state invalid drop
        iifname "wg-oob" ip saddr 10.90.253.1  ip daddr 10.90.252.20 tcp dport 8007  accept
        iifname "wg-oob" ip saddr 10.90.253.1  ip daddr 10.90.252.21 tcp dport 19532 accept
        iifname "wg-oob" ip saddr 10.90.253.10 ip daddr 10.90.252.20 tcp dport 8007  accept
        counter log prefix "msp_oob drop: " drop
    }
}
```
```
# /etc/systemd/system/msp-oob.service (pve-site-b)
[Unit]
Description=Host-plane forward rules (msp_oob)
# As built: also restarted with wg-oob, which comes back with forwarding=0 (RFC F-28)
After=network-online.target proxmox-firewall.service wg-quick@wg-oob.service
Wants=network-online.target
PartOf=wg-quick@wg-oob.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/msp/msp_oob.nft
ExecStartPost=/usr/sbin/sysctl -w net.ipv4.conf.wg-oob.forwarding=1 net.ipv4.conf.vmbr91.forwarding=1
ExecReload=/usr/sbin/nft -f /etc/msp/msp_oob.nft
ExecStop=/usr/sbin/sysctl -w net.ipv4.conf.wg-oob.forwarding=0 net.ipv4.conf.vmbr91.forwarding=0

[Install]
WantedBy=multi-user.target wg-quick@wg-oob.service
```
`vmbr0` must never forward (Linux checks forwarding on the *incoming* interface). That's why
host-plane VM updates come from **`apt-cacher-ng` on pve-site-b at `10.90.252.1:3142`**
(restricted to Debian/Proxmox repos), not a `vmbr91` → WAN path.

---

## 6. Components

### VM inventory (v0.1)
| VM | Site | Network | Role |
| --- | --- | --- | --- |
| edge-gw-a | A | vmbr0 + vmbr90 trunk | nftables, `wg0`, DNS, NTP, SSH bastion |
| alloy-gw-a | A | 101 | 8110 `.10`: per-tenant receivers, scrubbing, remote-write queue for 30 min of partition (F-50) |
| repo-sync-a | A | 101 | WAN 443 only, no tenant ingress; dated snapshots; signs repodata |
| repo-serve-a | A | 101 | plain HTTP to tenants, no WAN |
| ca-a | A | 101 | step-ca intermediate A |
| tenant-a-app-01 | A | 110 | Tenant A (C3), Alloy agent, auditd + yara canary |
| tenant-b-app-01 | A | 120 | 8122 `.21`: Tenant B (C2), Alloy agent, auditd + yara; own token/pool |
| dmz-proxy-a | A | 102 | 8102 `.10`: HAProxy, public HTTPS by SNI (C3 passthrough, C2 termination), no WAN |
| probe-a-110 | A | 110, `firewall=0` | permanent, **powered off** (`started=false`, `on_boot=false`); started only for drills |
| edge-gw-b | B | vmbr0 + vmbr90 trunk | as edge-gw-a |
| dmz-proxy-b | B | 202 | 8202 `.10`: HAProxy, DR side of the public names (own app-b key), no WAN |
| obs-core-b | B | 201 only | 8210 `.10`: Nginx mTLS write-only proxy, Loki/Prometheus on loopback, Grafana, Alertmanager |
| ca-b | B | 201 | step-ca intermediate B |
| pbs-b | B | vmbr91 only | PBS on Debian 13 (8220, `.20`), datastore `cloud-ref` (200 GiB disk) |
| audit-sink-b | B | vmbr91 only | Debian 13 (8221, `.21`), `systemd-journal-remote`: off-host copy of host journals |

VMID ranges: Site A 8100–8199, Site B 8200–8299 (validated in Tofu). Final VMIDs are set in
`variables.tf`. Startup order (2026-11-29, RFC section 6): kit VMs `on_boot` (never the probe),
tag `tier-edge|platform|alloy|tenant` from OpenTofu; the host-admin `startup` stage sets PVE
`startup` order 10/20/30/40 with `up` 45/20/10/0 s, `down` 60 s (setting it needs `Sys.Modify`
on `/`, so not OpenTofu: F-23; Tofu has `ignore_changes = [startup]`). Non-kit guests (mailcow)
have no order and start after the kit, about 45 s later than before (operator OK). Edge
`unbound`/`chronyd` restart on failure. Re-run `startup` after creating a kit VM.

### Tokens (PVE)
- `tofu-tenant@pve!cloud-ref`: tenant A: `/pool/cloud-ref`, VM storage, `vnetta`/`vnetadr`; may never attach `vmbr0`.
- `tofu-tenant-b@pve!cloud-ref` (Site A, 2026-11-29, operator decision: token + pool per tenant):
  `/pool/cloud-ref-tenant-b`, storage, `vnettb` only; Tofu provider `site_a_tenant_b`.
- `tofu-platform@pve!cloud-ref`: edge-gw dual-NIC (`vmbr0` + `vmbr90` trunk) only.
- probe token: `VM.PowerMgmt` on `probe-a-110` only.
- Datacenter token policy: expiry required, max 90 d, privsep required. Expiry watch: daily host
  timer `cloud-ref-token-expiry` (tokens stage) logs `auth.warning` at ≤ 14 days, `auth.crit` when
  expired; `tokens-check` fails below 14 days. Rotation (2026-11-29): `lab/push-stage.sh <site>
  rotate-tokens` (in-place `--regenerate`, ACLs kept; `ROTATE_FORCE=1` for all) then
  `lab/workstation/fetch-tokens.sh <site>`. A host stage instead of the planned
  `rotate-pve-tokens.yml`: hosts aren't Ansible-managed.

### Observability
- Agents: cgroup limits (`MemoryMax=192M`, `CPUQuota=15%`, 64 MB WAL), mTLS to **tenant-dedicated
  ports** on alloy-gw-a (`43171/43181` A, `43172/43182` B). nftables pins VLAN → port, and each
  receiver hardcodes `tenant_id`/`data_class` with rate limits (stock Alloy can't map client-cert CN).
- C3/C4 primary control: **allowlist** structured JSON fields (`timestamp, level, service,
  event_code, request_id`); free text dropped. Regex redaction is the secondary line.
- Security events (auditd, yara) go through a **separate pipeline**. As built 2026-11-29
  (`playbooks/obs.yml`): agents ship auditd (execve by auid >= 1000, identity files,
  `/tmp/canary`) and a 15 s yara scan of `/tmp` over OTLP/gRPC + mTLS (own cert from ca-a) to
  `43181` (A) / `43182` (B); the gateway drops agent labels, sets `tenant_id`/`data_class`/
  `stream=security` from the port, unwraps the line, drops hex audit fields, runs
  `config/scrub/patterns.json`, writes with `sec-tenant-<t>` cert to obs-core-b over `wg0`.
  Loki (loopback, `auth_enabled`, 31 d) via Nginx (issuer pinned to ca-a, CN → OrgID
  `security-tenant-<t>`, push only).
- App logs + alerting (2026-11-29, card v03-v05): synthetic tenant app (`cloud-ref-app` in the
  journal) → agent → 4317x; gateway sets `stream=app`, C3/C4 rebuilt from the allowlist
  (`stage.json` drop_malformed + `dict | toJson` template), corpus for all; OrgID
  `app-tenant-<t>`. Loki ruler (15 s): `PIIScrubbingBypassDetected` (corpus as one alternation),
  `CanaryAuditWatch`/`CanaryYaraHit`. Alertmanager (EPEL `prometheus-alertmanager`, loopback) →
  local pager sink (`cloud-ref-pager` in obs-core-b's journal; paging fields only). Deletion
  filter-and-delete, cancel 1 m, compactor 1 m.
- Metrics + dead-man (2026-11-30, card obs-metrics): agents send node metrics over OTLP to
  their app port; alloy-gw-a sets `tenant_id`/`data_class`/`site`, adds its own metrics and
  remote-writes (queue 2 x 45,000 samples, F-50) with `metrics.alloy-gw-a.msp.internal`
  to Nginx `/api/v1/write` (that cert only) → Prometheus (EPEL, loopback, 31 d, OOO 2 h).
  Grafana on obs-core-b loopback via SSH tunnel (`lab/workstation/grafana.sh`, password in
  Keychain `cloud-ref-grafana / admin`). Dead-man = Healthchecks.io + ntfy: `site-a-alive`,
  `site-a-to-b` (`/fail` when delivery > 45 s old), `site-b-alive` (Watchdog → Alertmanager →
  loopback forwarder). Ping URLs in Keychain `cloud-ref-deadman` (`lab/workstation/deadman-keys.sh`),
  on hosts root 0600, egress pinned to hc-ping.com's IPs (`playbooks/vars/deadman.yml` =
  `tofu/obs.tf` `deadman_ips`). Alert paging (2026-11-30, cards alert-paging, ntfy-selfhost): the
  pager sink sends paging fields to the **self-hosted ntfy** on the operator's third box
  (`NTFY_SSH`, `NTFY_PUBLIC_IP` in `.env`; `lab/workstation/ntfy-box.sh` sets it up, `--phone`
  copies the phone password): Debian's ntfy, phone reads over the tailnet (`http://<box>:2586`,
  user `phone`), obs-core-b publishes over HTTPS :8443 (pinned self-signed cert, `pager` token,
  Keychain `cloud-ref-ntfy`), box ufw admits 8443 from Site B only. 503 → AM retries. ntfy.sh is
  gone (F-58: its daily quota ran out). Drills read the topic via `lab/verify/ntfy-poll.sh`.
  Paging health (card paging-health): `cloud-ref-paging-probe` on obs-core-b (every minute: ntfy
  health over the pinned IPs, hourly priority-1 round trip, the sink's last delivery) pings the
  4th Healthchecks check `cloud-ref-paging`, which pages by email only (ntfy can't report itself).
  Box certificate (2026-11-30, card ntfy-cert-renew): `lab/workstation/ntfy-box.sh --rotate-cert`
  (new key on the box, pin old+new via `obs.yml --tags ntfy-pin -l obs-core-b`, switch, real round
  trip, pin new only; box rolls back on failure); probe exports the served cert's expiry
  (`cloud_ref_ntfy_cert_expiry_timestamp_seconds`), alerts `NtfyCertExpiring` (< 60 d),
  `NtfyCertUnknown`; `lab/verify/ntfy-cert-check.sh` daily (`--drill` rotates). Current
  certificate valid until 2029-11-29 (rotated twice on 2026-11-30).
- Platform coverage (2026-11-30, card metrics-coverage): Alloy agents on edge gateways, CAs and
  mirror hosts (no listener, 192M/15%) push node metrics + a textfile (unit state; edges: msp-edge
  counters, `ip_forward`) with their `alloy` cert to the own site's collector: alloy-gw-a :43190 /
  obs-core-b's new Alloy :43290 (→ Prometheus loopback). Alerts `PlatformMetricsMissing`,
  `PlatformUnitDown` (host/unit in the runbook anchor). Hosts outside the mirror: grafana repo,
  `includepkgs=alloy`; flows `cab_to_repo`, `edgeb_to_repo`.
- Host-plane metrics (2026-11-30, card hostplane-metrics): host stage `host-metrics` (both sites,
  `lab/push-stage.sh <site> host-metrics`, stores the host key in `lab/workstation/keys/`):
  `wg-metrics` peer of the own edge gateway (`.21`/`.22`, AllowedIPs = collector), Debian
  node exporter on the tunnel address + PVE textfile; Site B also pbs-b/audit-sink-b exporters,
  `msp_oob` rule wg-metrics -> vmbr91 :9100 from obs-core-b. Collectors pull (gateway counter
  `host_metrics`); `AuditUploadStale` alert. Order: stage, `bootstrap-edge.yml` (with `.env`),
  `edge-gw.yml`, firewall stage + confirm (host.fw 9100 rule), `obs.yml`.
- Log-source alerts (2026-11-30, after F-56): tenant agents export source readability (textfile,
  `cloud_ref_log_source_readable`) and Alloy's per-file read position; `LogSourceUnreadable`,
  `LogSourceLagging` page with the tenant. Pager sink threaded, curl killed after 30 s (F-57).
- alloy-gw-a holds one client cert **per tenant write pipeline**. obs-core-b Nginx maps CN →
  single `X-Scope-OrgID`, push endpoints only. Residual: root on alloy-gw-a can still forge writes.
- Prometheus `out_of_order_time_window: 2h`; Loki ruler hosts `PIIScrubbingBypassDetected`;
  deletion enabled (lab `delete_request_cancel_period: 1m`, assert with a retry loop).
- Partition buffering (F-50, V-04): Alloy's remote write bridges a partition from its WAL only
  until `max_keepalive_time` (45 m); once truncation reaches unsent data, all of it not already
  in the in-memory queue is lost, newest included (the queue keeps the oldest). Queue = 2 fixed
  shards x 45,000 = 30 min at a planned 50 samples/s (lab ~33/s, ~67 MiB). Logs: memory
  retries, 30-s backoff cap, 40 attempts (~18 min).
- Dead-man: **both sites** send empty-body heartbeat pings (systemd timers) to an external
  monitor in a third location, which judges split-brain. Paging template carries only
  alert name, severity, site, internal runbook URL.

### Regex corpus (built 2026-11-29)
Per-country IBAN length table (CH, LI, DE, AT, FR, IT) with word boundaries; dotted AHV
`\b756\.\d{4}\.\d{4}\.\d{2}\b`; undotted AHV only with context keywords (`ahv`, `avs`, `navs`,
`ssn`, `sozialvers`); PAN by BIN prefix. Negative corpus must pass untouched: `TLS13 HANDSHAKE
COMPLETE`, UUIDs, 32-char hex request/trace IDs. As built: `config/scrub/patterns.json` (11 RE2
patterns, one capture group each = what `stage.replace` replaces) and `corpus.json` (36 positive,
29 negative, published test values only); `lab/verify/regex-corpus-check.sh` runs them through Go
`regexp` (Alloy's engine) plus three must-fail mutants. Grouped PANs need a separator in every gap
(UUID-safe); a bare 13-digit number starting with 4 is redacted (Visa 13, accepted). The Alloy
config gets rendered from the same file with `sec-receivers`.

### PKI
Offline root → step-ca intermediates **ca-a** and **ca-b** (each site renews locally, so a Site A
outage doesn't expire Site B on day 7). 7-day leaves renewed daily (< 6 d left, F-43). As built 2026-11-29:
root only on the workstation (`~/Library/Application Support/cloud-ref/pki/`, encrypted,
passphrase Keychain `cloud-ref-pki / root-passphrase`; **back it up offline**); intermediates 1 y,
pathlen 0, critical name constraints (DNS `msp.internal`, own site's IPs); step-ca x509 policy
per site from the inventory (re-run `pki.yml` after adding hosts); platform host certs in
`/etc/cloud-ref/tls/` with an hourly check that renews below 6 days left (warning on failure, crit
below 24 h and once expired). Re-enrolment: `pki.yml` re-enrols any host without a valid
certificate (step-ca never renews an expired one); `--limit <host> -e reenroll=true` re-keys a
valid one and revokes the old serial. Still to come: Nginx issuer pinning per CN, tenant
enrolment, intermediate renewal before 1 year.

### Patching
`repo-sync-a` → one-way → `repo-serve-a`; tenants use `gpgcheck=1` + `repo_gpgcheck=1` and pin
snapshot dates (`staging` → `prod`). `repo_gpgcheck` does **not** stop update withholding (replayed
old metadata): Sprint 2 adds a snapshot-freshness check + stale-mirror alert. Site B guests pull
from Site A over `wg0` (accepted lab coupling). Freshly rebuilt `edge-gw-a`/`repo-sync-a` patch
from upstream (documented exception). As built 2026-11-29 (Site A, `playbooks/repo.yml`): curated
mirror, daily snapshot 03:00 into `staging`, `prod` by promotion
(four-eyes since 2026-11-30, card siteb-mirror: `lab/workstation/promote.sh staging`, two approver
keys `~/.ssh/cloud-ref-approver-{1,2}`, signers in the gitignored `lab/workstation/repo/promotion-signers`;
repo-sync-a and repo-serve-a both verify), clients flag > 9 days as stale.
The mirror key is generated on repo-sync-a; its public part lives in the gitignored
`lab/workstation/repo/`. Since sec-receivers also EPEL 10 and Grafana (Alloy, Loki), sorted by
signing key (pinned fingerprints); obs-core-b and ca-b use the mirror over `wg0`; edge-gw-b
patches from upstream like edge-gw-a. Snapshot now: `repo.yml -e sync=true`.

### Backups and audit
- pbs-b: per-tenant namespaces, `DatastoreBackup`-only tokens, **one PBS storage definition per
  tenant per host** with its own client-side key; keys escrowed via paperkey offline outside Site A.
  Lab limitation: pbs-b lives on pve-site-b (root there can wipe it); production adds off-domain
  immutable copy. RPO 24 h; cross-site RTO ≈ 15 min + dataset size / WAN throughput. V-08 in v0.2.
- PBS tokens (2026-11-30, card pbs-token-rotation): 89-day expiry; rotation `lab/push-stage.sh
  site-b pbs-rotate` (`ROTATE_FORCE=1` for all) then `pbs-keys.sh site-a` + `site-b`. Expiry of
  PBS and PVE kit tokens in the textfiles; alerts `TokenExpiring`/`TokenExpired`/`TokenNeverExpires`.
  Operator UI login `operator@pbs` (Admin, wg-oob, TOTP): `lab/workstation/pbs-operator.sh`
  (Keychain `cloud-ref-pbs / operator`, `--password` to the clipboard).
- Host audit (as built 2026-11-29, RFC F-34): **each PVE host seals its own journal** (journald
  FSS, 15 min epochs; verification key per host in the Keychain `cloud-ref-fss / <site>/host`)
  and uploads to `audit-sink-b` via `systemd-journal-upload`, plain HTTP inside `wg-oob`/`vmbr91`.
  The sink keeps an unsealed off-host copy: FSS on journal-remote breaks on late uploads. Uploads
  start at the journal's end at enrolment, retry forever; sink capped at 8 GiB.
  No Grafana apt repo on hypervisors.
- ISO A.8.15 claim is scoped to tamper resistance against compromised guests/gateways.

### Ingress (v0.2; Site A built 2026-11-30, card dmz-ingress)
DMZ VLANs 102/202 with a reverse proxy; C3 tenants use **SNI passthrough** (TLS terminates on the
tenant VM); public DNS failover provider goes in the DORA Art. 28/30 supply-chain register.
As built (Site A): edge-gw-a DNATs WAN `tcp/443` to dmz-proxy-a (`wan_to_dmz`); the WAN NIC's
hypervisor rule exists only with `SITE_A_INGRESS_OPEN=1` in `.env` (open since 2026-11-30, operator OK;
close = 0 + `tofu/run.sh apply -var power_on=true`). HAProxy (`playbooks/ingress.yml`,
`templates/haproxy-dmz.cfg.j2`): `app-a.<INGRESS_DOMAIN>` → TLS passthrough + PROXY v2 to tenant A
`:8443` (nginx, key generated there); `app-b.<INGRESS_DOMAIN>` → TLS ends on the proxy (own key) → HTTP +
X-Forwarded-For to tenant B `:8008`; unknown/no SNI closed; 50 conn/10 s, 20 concurrent per source.
Names and zone only in `.env` (`INGRESS_DOMAIN`, `INGRESS_ZONE`). Certificates: Let's Encrypt via
DNS-01 at deSEC from CSRs (`lab/workstation/ingress-certs.sh`; lego, ACME account in
`~/Library/Application Support/cloud-ref/acme`, no contact address; token Keychain `cloud-ref-desec /
token` via `desec-token.sh`, policy-scoped to the two A records + their `_acme-challenge` TXT);
daily LaunchAgent `cloud-ref.ingress-renew` 03:15 (installed by `install-schedule.sh`) renews below
30 days; textfile metric `cloud_ref_ingress_cert_expiry_timestamp_seconds`, alerts
`IngressCertExpiring` (< 21 d) / `IngressCertExpired`. Drill V-09 `lab/verify/ingress-check.sh` (41
checks) runs daily in the evidence runner.
Site B (2026-11-30, card dmz-ingress-site-b): router dst-nat WAN 443 → edge-gw-b (filled
`lab/router/mikrotik-ingress-b.rsc`, gitignored; the operator disabled two stale WAN 80/443 forwards
to a LAN host, F-64) → DNAT → dmz-proxy-b (8202) → DR VLANs 210/220 (`vnetadr`, new `vnetbdr`, no
token ACL). `SITE_B_INGRESS_OPEN=1`. Backends health-checked (F-63). Failover = operator:
`lab/workstation/failover.sh status|to-b [--fresh]|to-a|cleanup` (restore as V-08 for both tenants,
DR copies 8231/8241 with a hypervisor firewall written before boot, checks from the ntfy box,
deSEC A records switch only after a correct answer; cleanup waits out TTL 3600). Site B PBS
token `cloudref-site-b@pbs!tenant-b` (DatastoreReader on tenant-b for DR), storage `pbs-tenant-b`
on Site B, key escrowed. Drill V-10 `lab/verify/failover-check.sh` (23 checks, weekly; RTO 108 s;
no real DNS switch).

---

## 7. Drills (acceptance criteria)

| ID | Control | Corrected method |
| --- | --- | --- |
| V-01/V-02 | Egress + cross-tenant isolation | Two layers tested **separately**: hypervisor layer from `tenant-a-app-01` (packets never reach edge-gw-a, tcpdump shows nothing); gateway layer from `probe-a-110` (edge-gw-a drop counters rise). Includes RFC1918/100.64 targets. |
| V-03 | Scrubbing + access control | Allowlist + regex + negative corpus; alloy-gw-a read → 403 at Nginx; ruler alert; deletion asserted with retry. |
| V-04 | WAN partition | Dead-man fires < 90 s (partition, not outage); WAL keepalive + sized send queue hold the backlog, drain after recovery; past a test-scoped keepalive a small queue keeps only the oldest, no OOM (F-50). |
| V-05 | Detection-pipeline canary | auditd watch + yara rule on `/tmp/canary` reach Alertmanager < 60 s (tests the pipeline, not detection quality). |
| V-06 | Repo + state hygiene | `dnf` via repo-serve-a, zero tenant egress; `.tfstate`/plan are ciphertext. |
| V-07 | edge-gw-a rebuild | Destroy/rebuild via the **Day-0 temporary SSH path**, new `wg0` key, re-key peers, re-run V-01/V-02; timed. Location-dependent for the home site. |
| V-08 | PBS restore | Restore latest tenant-a snapshot on Site B, boot isolated, checksums, within RTO. Built: `v08-check.sh` (RTO 37 s, 10 GiB thin). |

---

## 8. Sprint 1 validation spike (Site A only)

Three VMs: `edge-gw-a`, `tenant-a-app-01`, `probe-a-110` (powered off). Each test writes
`evidence/<test>-<timestamp>.json`. `$PVE = https://10.90.253.1:8006/api2/json`.

**Test 1: negative permission checks.** Setup: empty tenant-B VNet `vnettb` (VLAN 120) with no
`tofu-tenant` ACL; scratch VM outside the pool (e.g. 9001).
1. Positive: `tofu apply` with `tofu-tenant` creates tenant-a-app-01 (clone, VNet NIC, firewall
   options, `ipfilter-net0`, rules), no SSH block.
2. Negative (HTTP 403, config `digest` unchanged): NIC to `vmbr0`; NIC to `vnettb`; change VM
   9001; `GET /nodes/<node>/network`; token without expiry rejected by policy.
   ```
   curl -sk -o /dev/null -w '%{http_code}\n' -X PUT \
     -H "Authorization: PVEAPIToken=tofu-tenant@pve!cloud-ref=$TOFU_TENANT_SECRET" \
     --data-urlencode 'net1=virtio,bridge=vmbr0' \
     "$PVE/nodes/$PVE_NODE/qemu/$TENANT_A_VMID/config"   # expect 403
   ```
3. `tofu-platform` inverted: may attach `vmbr0` + trunk on edge-gw-a; 403 on tenant-a-app-01 and 9001.
4. Probe token: start/stop probe only; 403 on probe config and on starting tenant-a-app-01.

**Test 2: layered isolation + fail-closed gateway.**
1. Allowed flows: Ansible via ProxyJump; DNS/NTP to `10.90.110.1` once configured.
2. Hypervisor layer: from tenant-a-app-01 `curl -m5 https://1.1.1.1`, `nc -zw3 <site-LAN IP> 443`,
   `nc -zw3 10.90.120.1 22` all fail; `tcpdump -ni eth1.110 host 10.90.110.21 and not port 22` on
   edge-gw-a sees none of them.
3. ipfilter: `ip addr add 10.90.110.99/24 dev eth0; ping -I 10.90.110.99 -c3 10.90.110.1`: no reply,
   nothing from `.99` on edge-gw-a.
4. First boot with ipfilter: apply/destroy tenant-a-app-01 ten times; first-boot networking works every time.
5. IPv6: edge-gw-a `net.ipv6.conf.all.forwarding=0`; tenant `curl -6` to any public v6 fails;
   host `ip -6 addr show dev vmbr90` empty.
6. Gateway layer: start probe, repeat step 2 from it; `nft list counters` on edge-gw-a rise,
   nothing leaves `eth0`; stop probe.
7. Fail-closed cases:

   | Case | How | Expected |
   | --- | --- | --- |
   | Broken ruleset at boot | syntax error, reboot | `nftables.service` failed, `ip_forward=0` |
   | Bad reload | syntax error, `systemctl reload nftables` | old ruleset stays loaded |
   | Service stopped | `systemctl stop nftables` | gate stops, `ip_forward=0` |
   | Manual flush | `nft flush ruleset`, `nft delete table inet msp-edge` | flush watchdog: `ip_forward=0`, gate stopped within 15 s, `crit` log; tenant blocked meanwhile; probe gets nothing out |

**Test 3: host firewall coexistence (Site A host).**
1. From workstation over `wg-oob`: `https://10.90.253.1:8006/` → 200; `ssh <user>@10.90.253.1 true` works.
2. From edge-gw-a's `vmbr0` address: `:8006` times out, `:22` fails.
3. Spoof: `nping --tcp -p 8006 --source-ip 10.90.253.10 <host LAN IP>` from edge-gw-a; no SYN-ACK leaves the host.
4. Load `msp_oob` on Site A too (inert there); restart `proxmox-firewall` and `msp-oob`; after each,
   `nft list tables` shows both proxmox-firewall tables and `inet msp_oob`, steps 1–3 hold.
5. `sysctl net.ipv4.conf.vmbr0.forwarding` = 0; `nftables.service` disabled (or no `flush ruleset`
   in `/etc/nftables.conf`). If PVE needs `vmbr0` forwarding itself, that's a design finding.
6. Record `lsmod | grep br_netfilter` and `sysctl net.bridge.bridge-nf-call-iptables`; if loaded,
   confirm guest traffic still flows with `msp_oob` loaded.
7. Site B later: pve-site-a → pbs-b backup passes both proxmox-firewall and `msp_oob`; other
   `wg-oob` → `vmbr91` traffic is logged as `msp_oob drop:` and dropped.

---

## 9. What's built (this repo)

| Path | What it does |
| --- | --- |
| `lab/bootstrap-pve-host.sh` | Host-admin stages, run as root on a PVE 9.x host. **`wg-oob`**: installs `wireguard-tools` if missing, refuses a port already in use (first run and on any port change), checks route conflicts on first run, generates `/etc/wireguard/wg-oob.key` on the host (600), writes `/etc/wireguard/wg-oob.conf` (private key loaded via `PostUp`, so the config holds no secret), enables `wg-quick@wg-oob`, restarts only if config changed, then verifies listen port, public key, operator peer and address. Warns with the three needed `host.fw` lines if the PVE firewall is already enabled. Prints the host public key. **`status`**: `wg show` + unit state. Inputs via env: `WG_OOB_ADDR`, `OPERATOR_WG_PUBKEY`, optional `OPERATOR_WG_IP` (`.10`), `WG_OOB_PORT` (default 51821, from `SITE_*_WG_OOB_PORT` in `.env`). Doesn't touch Tailscale or the firewall. Rollback: `systemctl disable --now wg-quick@wg-oob`. **`firewall`** (E-01 split): `cluster.fw` (`local_network` alias + `management` IPSet = operator), `host.fw` with `nftables: 1` (WAN `udp/<wg-oob port>`, `:8006`/`:22` from the operator on `wg-oob`, temporary `tailscale0` + `udp/41641` until `tailscaled-off`, `FW_TAILSCALE_TEMP=0` drops them), `pveproxy` on all addresses with `POLICY=deny`, `ALLOW_FROM=127.0.0.1,::1,<operator>`. Refuses to replace an enabled unmanaged `host.fw` or a non-trivial `cluster.fw`. Backs up all three files, arms a transient `cloud-ref-fw-rollback` timer (`FW_ROLLBACK_SECS`, default 600) before changing anything; **`firewall-confirm`** cancels it after the workstation checks pass. |
| `lab/bootstrap-pve-host.sh` **`tokens`** | Datacenter `token-policy` (`require-expiry`, `max-lifetime` 90 d, `require-privilege-separation`). Pools `cloud-ref` (tenant VMs), `cloud-ref-platform` (edge-gw, probe), `cloud-ref-templates`. Roles `CloudRefVM`, `CloudRefStorage`, `CloudRefNet` (`SDN.Use` only), `CloudRefClone`, `CloudRefProbe`; no `Sys.*`. Users `tofu-tenant`, `tofu-platform`, `tofu-probe` `@pve` (no password), privsep tokens `!cloud-ref`, 89 d. ACLs set for user and token: tenant → own pool, templates (clone), VM storage; platform → own pool, templates, storage, `/sdn/zones/localnetwork/vmbr0`; probe → `/vms/<probe>` power only. VNet ACLs come with `sdn`. Secrets go only to `/root/cloud-ref/tokens/*.secret` (0600). Inputs: `VM_STORAGE` (from `SITE_*_VM_STORAGE`), optional `PROBE_VMID` (8150/8250), `TOKEN_DAYS`. Never regenerates an existing token. |
| `lab/bootstrap-pve-host.sh` **`sdn`** | Adds `vmbr90` to `/etc/network/interfaces` (VLAN-aware, `bridge-ports none`, no address, `post-up` disables IPv6) after checking there are no pending GUI changes and no running-vs-file drift (`ifquery -a -c`); reloads, and restores the file if host addresses or default routes changed. VLAN zone `cloudref` on `vmbr90`; VNets per site (A: `vnetta` 110 tenant A, `vnettb` 120 tenant B; B: `vnetadr` 210). ACLs: tenant `SDN.Use` on its own VNet only (none on `vnettb`, for Test 1), platform on `localnetwork/vmbr90`. `/etc/sysctl.d/90-cloud-ref-guest-nets.conf`: IPv6 off, IPv4 forwarding off on `vmbr90` + kit VNets (host is no router on guest networks, F-22). Needs the `tokens` stage first. |
| `lab/bootstrap-pve-host.sh` **`template`** | ASM-01 via glibc hwcaps: `x86-64-v3` → `x86_64` image + CPU `x86-64-v3`, else `x86_64_v2` + `x86-64-v2-AES`. Downloads the newest *dated* AlmaLinux 10 GenericCloud build (or `TEMPLATE_IMAGE`) to `/root/cloud-ref/images/`, verifies `CHECKSUM.asc` against the pinned AlmaLinux 10 key (`EE6DB7B98F5BF5EDD9DA0DE5DEE5C11CC2A1E572`, cross-checked with keys.openpgp.org) and the sha256, then builds `tmpl-almalinux-10` (VMID 8190 / 8290) in `cloud-ref-templates`: q35, virtio-scsi-single, serial console, agent, cloud-init drive, no NIC; source and hash in the description. Leaves an existing template alone. |
| `lab/verify/template-check.sh` | Host: template flag, name, CPU matches host level, signed source recorded, cloud-init drive, no NIC, pool. API: tenant/platform read 200 and write 403; probe read/write 403 (write probe carries a bogus digest). |
| `lab/verify/sdn-check.sh` | Host: `vmbr90` VLAN-aware, no port, no address, IPv6 off, VNet bridges up, host not a router on `vmbr90`/VNets (no address, IPv6 off, IPv4 forwarding 0). API (`/access/permissions` per token): tenant may use only its own VNet; platform `vmbr0` + `vmbr90`, no tenant VNet. |
| `lab/workstation/fetch-tokens.sh` | Moves pending secrets into the login Keychain (service `cloud-ref-pve`, account `<site>/<user>!cloud-ref`) via `security -i` on stdin, replacing an older item, and deletes the host copy only after the Keychain returns exactly the new secret and it authenticates (`/version` 200). |
| `lab/verify/tokens-check.sh` | Pre-VM part of Test 1 per token over `wg-oob`: own pool 200, other pools and non-kit VMs 403, no host network or cluster-option leak; on the host, the policy refuses no-expiry, no-privsep and > 90 d tokens; expiry watch timer active and every token more than 14 days from expiry. Evidence `evidence/tokens-<site>-*.json`. |
| `tofu/` (`versions.tf`, `providers.tf`, `variables.tf`, `checks.tf`) | OpenTofu ≥ 1.10, `bpg/proxmox` 0.124.0 (lock file committed). `encryption`: `pbkdf2` + `aes_gcm`, `enforced = true` for state and plan. Aliased providers `site_a_tenant` / `site_a_platform` (one per token) on `https://10.90.253.1:8006/`, API token only, no `ssh` block, `insecure = true` (self-signed PVE cert; path is `wg-oob`). `checks.tf`: each token reads its own pool (smoke test, creates nothing). Local state `tofu/terraform.tfstate` (gitignored, ciphertext). |
| `tofu/modules/vm-firewall` | E-02: `ipfilter-net0` IP set, allow rules (bound to `net0`), options (`enabled`, `ipfilter`, `macfilter`, DHCP/NDP/RA off, policies DROP) that `depends_on` set and rules. |
| `tofu/spike-site-a.tf` | `edge-gw-a` 8101 (platform, `cloud-ref-platform`; `vmbr0` `link_down` until it has a public IP, `vmbr90` trunk `101;102;110;120`), `tenant-a-app-01` 8121 (tenant, `cloud-ref`, `vnetta`, firewall module, `10.90.110.21`), `probe-a-110` 8150 (platform, `vmbr90` tag 110, firewall off, never started by Tofu, `ignore_changes = [started]`). Full clones of 8190, cloud-init user `ops` with `~/.ssh/cloud-ref_ed25519.pub`. VMID range check via `terraform_data` precondition. `power_on` (default false) gates start: two-phase first boot. |
| `tofu/outputs.tf` | `topology_contract` (schema_version 1): per host `site`, `role`, `tenant`, `data_class`, `address` (edge-gw: `wg0` `10.90.254.x`; guests: VLAN address), `jump` (host to ProxyJump through), `vm_id`. Precondition: every jump names a host in the contract. |
| `config/inventory/tofu_inventory.py` | Ansible dynamic inventory (stdlib only): reads the contract via `tofu/run.sh output -json` (or `TOPOLOGY_CONTRACT_FILE`), refuses unknown `schema_version`, invalid names, unknown or chained jumps. Groups `site_*`, `role_*`, `tenant_*`, `dataclass_*`; host vars `ansible_host`, `ansible_user: ops`, `cloud_ref`, ProxyJump via the jump host's address. |
| `ansible.cfg` + `playbooks/bootstrap-edge.yml` | Day-0 for `role_edge_gw`: `ip_forward=0`, `rp_filter=1`, IPv6 forwarding off; `wireguard-tools`, `nftables`, `chrony` (NTS upstreams); `wg0` key generated on the gateway, `wg0` = `10.90.254.x/24` `udp/51820` with the operator peer `.10`; Day-0 `inet msp-edge` (input/forward policy drop; `wg0` transport, SSH from the operator on `wg0`, SSH on `eth0` only from `DAY0_SSH_SOURCE` while set), loaded with a `systemd-run` rollback that flushes unless a fresh SSH connection gets in. Fetches the `wg0` public key to `lab/workstation/keys/` (gitignored). Full ruleset + forward gate = `edge-nft`. |
| `playbooks/edge-gw.yml` (+ `templates/`, `vars/site-a.yml`) | edge-nft: trunk `eth1` pinned address-free (NM `no-auto-default=*`), VLAN subinterfaces `eth1.<id>` = `10.90.<id>.1/24` (A: 101, 110, 120). Atomic `/etc/nftables/msp-edge.nft` (`flush ruleset` in-file, `nft -c` validated): input policy drop (wg0 transport, SSH from the operator on `wg0`, per VLAN DNS/NTP/ping only to its own `.1` from its own subnet on its own subinterface, counted drops); forward policy drop with named counters `vlan<id>_to_private` / `vlan<id>_to_wan` / `forward_drop` (nothing forwarded yet: INV-05). Forward gate `cloud-ref-forward-gate.service` (`BindsTo=nftables.service`, `ExecStartPre` checks the table, `ExecStop` → `ip_forward=0`). Flush watchdog `cloud-ref-flush-watchdog.timer` (10 s, R-03). `unbound`: per-VLAN views with only that VLAN's `*.msp.internal` names, `local-zone "." refuse` (non-recursive). `chrony` serves the VLANs via `/etc/chrony.d`. `unbound`/`chronyd` drop-ins: `Restart=on-failure`, no start limit. Ruleset loads with a rollback (`systemctl stop nftables`, which also closes the gate) cancelled after a fresh SSH connection. `bootstrap-edge.yml` leaves all of this alone once it is present. |
| `lab/verify/edge-nft-check.sh` | Both sites (Site B: gateway half only until it has a tenant VM); inter-site `wg0` ping to the other gateway. Gateway: table, gate active + `ip_forward=1`, flush watchdog running and recent, no rollback pending, VLAN addresses, trunk address-free, unbound on each VLAN. From `tenant-a-app-01` via the gateway jump: own and gateway names resolve, internet and other-tenant names refused, NTP answers. |
| `lab/verify/test-1.sh` | Test 1, VM level (pre-VM part = `tokens-check.sh`). Write probes carry a wrong digest: PVE checks permissions (incl. bridge access) first, so 403 = forbidden, 500 "checksum mismatch" = permitted and nothing applied; real digests are compared before/after as root. Tenant: own VM + own VNet permitted; `vmbr0`, `vmbr90`, `vnettb`, edge-gw, probe, non-kit VM forbidden. Platform: edge-gw on `vmbr0` + trunk permitted; tenant VNet, tenant VM, non-kit VM forbidden. Probe: start/stop own (really run), config write and starting edge-gw/tenant forbidden. |
| `lab/verify/test-2.sh` | Test 2. `isolation` (steps 1-3, 5, 6): tenant (hypervisor layer) and probe (gateway layer) try WAN, host public, host management, CGNAT, other tenant's gateway, platform gateway, own gateway SSH, public IPv6; evidence = `msp-edge` named counter deltas + read-only AF_PACKET captures on edge-gw-a (tenant: no frames at the gateway; probe: counters rise, nothing leaves `eth0`); ipfilter spoof with an allowed flow (DNS from `.99` dropped, from `.21` answered); probe tries the host as router (public IPv4, link-locals incl. the host's EUI-64 one, `2001:db8` source), nothing on the host uplink. `fail-closed` (step 7): bad reload keeps the old ruleset; stopped service takes gate and forwarding down; manual flush and table delete: the flush watchdog closes gate and forwarding within 15 s and logs `crit`, tenant blocked meanwhile, probe gets nothing out of `eth0`; broken ruleset at boot = nftables failed, gate off, `ip_forward=0`. Each case restored; a 10-minute safety timer restores the ruleset if a case hangs. `first-boot [n]` (step 4): replaces tenant-a-app-01 n times (default 10) via targeted phase 1 (`power_on=false`) + phase 2; checks new MAC, stopped VM with complete `<vmid>.fw` between phases, then first-boot address, SSH, DNS, cloud-init done, NM keyfile, single boot, WAN blocked; no drift at the end. |
| `lab/bootstrap-pve-host.sh` **`startup`** | Boot order of kit VMs (VMs tagged `cloud-ref` only): maps `tier-<name>` tags to `startup` order/up/down, warns about an `on_boot` kit VM without a tier tag, verifies the result, lists every VM's `onboot`/`startup`. |
| `lab/verify/startup-check.sh` | Startup drill: config (onboot, startup per tier, probe never on boot, no Tofu drift); `pvenode stopall`/`startall --vms` on the kit VMs only: shutdown sequential in reverse order (PVE task log), tenant starts after the edge's up delay, edge ready (gate, `ip_forward=1`, DNS on the tenant VLAN) before the tenant starts (margin recorded), tenant DNS/NTP afterwards, non-kit guests not restarted. |
| `lab/bootstrap-pve-host.sh` **`rotate-tokens`** | Regenerates kit token secrets in place (`pveum user token modify --regenerate`, new `TOKEN_DAYS` expiry) for tokens with ≤ `ROTATE_WITHIN_DAYS` (14) left, or all with `ROTATE_FORCE=1`; refuses while a secret still waits on the host; verifies expiry, privsep and unchanged token ACLs; logs `auth.notice`. The `tokens` stage also installs the daily expiry watch. |
| `lab/verify/token-rotation-check.sh` | Rotation drill (rotates for real): old secrets 401 right after the host step, `fetch-tokens.sh` proves the new ones, permissions identical, fresh expiry, privsep, `tokens-check` + Tofu plan clean, expiry-watch drill (100-day threshold, `[drill]`-tagged) logs one warning per token. |
| `lab/bootstrap-pve-host.sh` **`host-plane`** | Site B only (after the `firewall` stage added the `vmbr91` rules): `vmbr91` `10.90.252.1/24` (guarded like `vmbr90`); `apt-cacher-ng` from `/etc/cloud-ref/apt-cacher-ng` (Debian, security, PBS repo only, F-31); chrony serves `vmbr91`; `msp_oob` + `msp-oob.service` (tied to `wg-oob`, F-28) + ifupdown2 hook (F-35); pool `cloud-ref-hostplane`; Debian 13 image (SHA512 from cloud.debian.org, F-26); pbs-b 8220 and audit-sink-b 8221 via `qm` with guest firewalls before first boot, configured over SSH from the host (`/root/cloud-ref/hostplane/id_ed25519`): apt via the cache, NTP from the host, PBS + datastore, journal-remote (capped, restart-safe). |
| `lab/bootstrap-pve-host.sh` **`audit-upload`** | Both hosts: per-host FSS key (verification key → `fetch-fss-key.sh`), journald sealing on, `systemd-journal-upload` to audit-sink-b starting at the journal's end (F-29), retrying forever (F-33). |
| `lab/workstation/fetch-fss-key.sh` | `site-a`/`site-b`: moves a host's FSS verification key into the Keychain (`cloud-ref-fss`, `<site>/host`), proves the read-back, deletes the host copy. |
| `lab/verify/hostplane-check.sh` | 58 checks: host plane on pve-site-b, cache allow/deny, `msp_oob`, VM firewalls and pool, OpenTofu tokens blind to the host plane, egress from inside the VMs, PBS/journal-remote, **Test 3 step 7** (E-01 from Site A and the operator, drops logged), audit arrival and per-host seal verification with the offline keys. |
| `lab/bootstrap-pve-host.sh` **`pbs-tenants`** | Site B: on pbs-b (host-plane key) namespaces `tenant-a`/`tenant-b`, users `cloudref-site-{a,b}@pbs` (no password), tokens per tenant via the API (F-36) with `DatastoreBackup` on their namespace only; prune jobs 7/4/3, GC daily, verify weekly. Secrets only to `/root/cloud-ref/pbs/` on pve-site-b. |
| `lab/bootstrap-pve-host.sh` **`pbs-storage`** | Per host, secrets on stdin (only via `pbs-keys.sh`): storages `pbs-<tenant>` (A: tenant-a, tenant-b; B: tenant-a DR), fingerprint pinned, client-side key autogenerated, secret written to `.pw` without argv (F-38); daily job `cloud-ref-<tenant>` 02:30 for the site's tenant VMs (by tag; re-run after adding VMs). |
| `lab/workstation/pbs-keys.sh` | `site-a`/`site-b`: token secrets from pve-site-b into the Keychain (`cloud-ref-pbs`, `<site>/<tenant>`), proven against pbs-b; runs `pbs-storage` on the site's host with them on stdin and pbs-b's fingerprint; escrows each client-side key in the Keychain (`cloud-ref-pbs-key`, base64). |
| `lab/verify/pbs-check.sh` | Config: namespaces, exact token ACLs, retention jobs, storages active with pinned fingerprint, escrow = host key (by hash), jobs. Token isolation from the workstation. `--drill`: real encrypted backup of tenant-a-app-01, other tenant can't see it, own token can't delete it, server verify, restore to scratch 8199 (not started, new MAC) and removal. |
| `tofu/pki.tf` | `ca-a` 8112 (Site A, `vmbr90` tag 101, `10.90.101.12`) and `ca-b` 8212 (Site B, tag 201, `10.90.201.12`): platform token and pool, `tier-platform`, hypervisor firewall: 443 from own VLAN, SSH from the gateway, DNS/NTP to the gateway only. In the contract as role `ca`. |
| `lab/workstation/pki-root.sh` | Offline root: `init` (EC P-256, 10 y, encrypted, passphrase generated into the Keychain), `sign site-a\|site-b <csr> <crt>` (intermediate from a fixed template), `cert`. |
| `playbooks/pki.yml` | CAs: verified step-ca/step-cli RPMs pushed (no egress; `disablerepo: *`), key and passwords generated on the CA, CSR signed by the root on the workstation, JWK provisioner, `ca.json` with per-site policy and 7-day cap, `step-ca` on 443. Platform hosts: root trust, host certificate from a one-time token, hourly renewal timer. Idempotent. |
| `lab/verify/pki-check.sh` | 57 checks with `--drill`: root offline, intermediate constraints, per-site policy refusals, host certificates and renewal, S-02 drill (ca-a down). |
| `lab/verify/reenroll-check.sh` | 31 checks, `[host]` (default edge-gw-a): renewal threshold, renewal failure logged with hours left, a 5-minute certificate expires (unit fails, crit, CA refuses renewal), `pki.yml` re-enrols it, `-e reenroll=true` re-keys and the old certificate's renewal is refused as revoked. |
| `config/scrub/` + `lab/verify/regex-corpus-check.sh` | Redaction patterns and corpus as data; 134 checks via `lab/verify/scrub` (Go, stdlib: RE2 + `stage.replace` semantics): compile, one group, coverage, exact positive output, stable re-scrub, negatives unchanged, mutants caught. |
| `tofu/repo.tf` | `repo-sync-a` 8113 and `repo-serve-a` 8111 (VLAN 101, platform). Firewalls: sync out 443 anywhere + SSH to serve; serve in 80 from Site A ranges + SSH from gateway and sync. Tenant and ca-a firewalls allow out 80 to `.11`. |
| `playbooks/vars/site-a.yml` exceptions | `edge_wan_egress` (repo-sync-a 443, masqueraded, counter `repo_sync_wan`), `edge_internal_flows` (VLAN 110/120 → repo-serve-a:80, counters `vlan1x0_to_repo`), `edge_dns_recursive` (repo-sync-a). The only forwarding the gateway does. |
| `playbooks/repo.yml` | Package list from the clients; repo-sync-a: HTTPS mirrors, tools, mirror key and push key generated there, `cloud-ref-repo sync\|promote\|push\|status`, daily timer; repo-serve-a: push account bound to `cloud-ref-repo-receive` (signature check, atomic swap), nginx from its own snapshot, GET only; clients: mirror as the only repo, both checks, freshness timer. |
| `tofu/obs.tf`, `tofu/tenant-b.tf` | alloy-gw-a 8110 (`tier-alloy`, receivers in from the tenant VLANs, out 443 to obs-core-b and ca-a), obs-core-b 8210 (40 GiB, in 443 from alloy-gw-a only, out to ca-b and the mirror over `wg0`), tenant-b-app-01 8122 (tenant B's token/pool, `vnettb`). Tenant firewalls allow ca-a:443 and their own receiver port. |
| `playbooks/vars/site-*.yml` `edge_intersite_flows` | First inter-site forwarding: `alloy_to_obs` (101.10 → 201.10:443), `obs_to_repo` (201.10 → 101.11:80), counted; their far ends are AllowedIPs of the other gateway's `wg0` peer (`bootstrap-edge.yml`, changed in place with `wg set`, never `syncconf`: F-44). Site A tenant flows: `vlan1x0_to_ca`, `vlan1x0_to_sec`. |
| `playbooks/pki.yml` + `tasks/step-cert.yml` | Play 2 serves every host (edge, CA, app, alloy_gw, obs_core): `host` cert, plus `alloy` cert (group alloy) on tenants and alloy-gw-a, plus `sec-tenant-<t>` write certs on alloy-gw-a (names added to ca-a's policy). One renewal script/timer for every cert in `/etc/cloud-ref/tls/`. |
| `playbooks/obs.yml` (+ `templates/loki.yaml.j2`, `nginx-obs.conf.j2`, `alloy-gw.alloy.j2`, `alloy-agent.alloy.j2`) | Loki + Nginx on obs-core-b, per-tenant pipelines on alloy-gw-a, auditd/yara/Alloy on the tenants (see Observability). Idempotent. |
| `lab/verify/sec-receivers-check.sh` (+ `sec-query.py`) | 44 checks: marked events from both tenants under their own OrgID only, gateway labels, IBAN/PAN/AHV/hex redacted and no raw value anywhere, yara and audit canary arrive; proxy: forged OrgID ignored, reads/labels/ready/GET 403, no cert 400, non-pipeline and ca-b certs 403, Loki port closed, ca-b refuses a pipeline name; receivers: own port only, no client cert refused, agent cert accepted, agent limits. |
| `lab/verify/v03-check.sh` (+ `v03-query.py`) | V-03, 25 checks: allowlist (A, C3), regex + all corpus negatives (B, C2), isolation, app cert 403 for query/labels/delete/rules, bypass push pages `PIIScrubbingBypassDetected` (A only, paging fields only), deletion via API with retry loop, other lines kept, alert resolves. |
| `playbooks/obs.yml` (obs-metrics) + `templates/prometheus*.j2`, `grafana/`, `deadman-*.j2`, `files/grafana/` | Prometheus + rules (Watchdog, `SiteATelemetryStale`), Alertmanager dead-man route, Nginx remote-write location, Grafana (loopback, provisioned data sources per OrgID + overview dashboard), dead-man forwarder (B) and heartbeat timer (A, 15 s). `-e metrics_queue_test=true` = V-04's test-scoped 200-sample queue. |
| `lab/verify/metrics-check.sh` | Listeners loopback-only, remote write only with the metrics cert (no reads, other certs 403), series and gateway labels, delivery fresh, pinned egress (monitor yes, anything else no), ping URL files, heartbeats, monitor all up, Grafana login/anonymous/sign-up/data sources/dashboard via the tunnel. |
| `lab/verify/alert-paging-check.sh` | 22 checks: topic custody (root 0600, = Keychain, not in unit/argv/journal), dynamic-user sink, pin, synthetic alert pages FIRING with paging fields only (leak markers stay out), resolved at low priority, real canary on tenant B pages both canaries, no delivery failures, edge counter. |
| `lab/verify/paging-health-check.sh` | 19 checks: probe URL custody and timer, forced round trip readable on the topic, four checks up; ntfy path cut on edge-gw-b: `cloud-ref-paging` down < 150 s while the dead-man checks stay up, real delivery fails and is retried late, probe names the reason; heal: check up again, sink state recovered. |
| `lab/verify/coverage-check.sh` | Every kit host delivers (labels, no sample loss over 5 min), no tenant labels on platform series, edge counters = nft's named counters, gate/table metrics, agents loopback-only with limits, grafana repo Alloy-only beside the base repos, flows counted, receivers need a certificate and are closed to tenant VLANs; `--drill`: ca-b's agent stops → `PlatformMetricsMissing` pages via ntfy, resolves. |
| `lab/verify/hostplane-metrics-check.sh` | 34 checks: four hosts up with PVE/PBS/audit metrics, wg-metrics peer and AllowedIPs, exporters on their own address only, firewall rules, negative paths (tenant, ca-a, ca-b, host -> receivers), counters; `--drill`: pbs-b exporter stops → page with `#pbs-b`, resolves. |
| `lab/verify/log-source-check.sh` | Readability + read position per tenant source, rules loaded; drill: tenant B's audit log root-only → `LogSourceUnreadable` pages (critical, tenant b), restored, resolves. |
| `lab/workstation/ntfy-box.sh`, `lab/verify/ntfy-poll.sh` | Self-hosted ntfy on the operator's third box (Debian package, tailnet :2586 for the phone, HTTPS :8443 pinned cert + `pager` token for obs-core-b, ufw 8443 from Site B only, deny-all); drills read the topic over the tailnet as `phone`. |
| `lab/bootstrap-pve-host.sh` **`pbs-rotate`**, **`pbs-operator`** + `lab/workstation/pbs-operator.sh`, `lab/verify/pbs-rotation-check.sh` | Site B: regenerate due pbs-b token secrets in place (ACLs kept, new 89-day expiry, refuses while a secret waits); operator@pbs UI login (Admin, password via shadow.json hash, login proven, never reset on re-runs). Drill (32 checks): expiring alert, due vs forced rotation, old 401 / new 200, storages active, ACLs unchanged. |
| `lab/verify/fss-check.sh` | F-60 drill: rotates both hosts' journals, every closed sealed file clean or repeated-final-epoch only, a one-byte-tampered copy rejected by the same rule (copy removed). |
| `lab/workstation/promote.sh`, `playbooks/files/repo/cloud-ref-promotion-verify`, `lab/verify/promotion-check.sh` | Four-eyes promotion: request (snapshot + manifest hash) signed by two approvers; verified on repo-sync-a before promoting and on repo-serve-a before accepting a tree. Drill (15 checks): five bad promotions refused, an unapproved push by repo-sync-a root refused, ca-b a full mirror client. |
| `lab/verify/v08-check.sh` | V-08 (18 checks): marker + fresh backup on Site A, temporary restore storage on Site B with Site A's key from the Keychain escrow, restore to 8230 on `vnetadr` link down, marker sha256 from the restored disk (ro loop mount) before boot, agent answers, RTO < 15 min, Site B's own key refused, everything temporary removed. |
| `lab/evidence/run.sh`, `suites.conf`, `accepted.conf`, `install-schedule.sh` | Scheduled evidence runner (DORA Art. 25): LaunchAgents daily 04:30 / weekly Sunday 05:30 on the workstation (agent + Keychain keys loaded, wg-oob preflight), per-suite logs + evidence JSON, accepted failures (F-18 only), signed bundle (`~/.ssh/cloud-ref-evidence`) archived on audit-sink-b (`/var/lib/cloud-ref/evidence`, hash-chained manifest), ntfy page on failure, Healthchecks check `cloud-ref-evidence` (success or /fail). Log: `~/Library/Logs/cloud-ref-evidence.log`. |
| `tofu/dmz-site-b.tf`, `lab/workstation/failover.sh`, `lab/verify/failover-check.sh`, `lab/router/mikrotik-ingress-b.rsc.example` | Site B DR ingress and operator-triggered failover (see Ingress). |
| `tofu/dmz.tf`, `playbooks/ingress.yml`, `lab/workstation/{desec-token,ingress-certs}.sh`, `lab/verify/ingress-check.sh` | DMZ ingress (Site A): proxy VM + firewall, edge DNAT/flows in `vars/site-a.yml` (`edge_ingress`), keys/CSRs on the hosts, ACME on the workstation, deploy, renewal, V-09 drill (see Ingress). |
| `lab/verify/v07-check.sh` | V-07 (card v07-edge-rebuild): default dry run (preflight: wg0, operator at OPERATOR_PUBLIC_IP, WAN MAC pinned = `SITE_A_EDGE_WAN_MAC`, key handed over, cert serials, ca-a health, the replace plan = VM + 4 firewall resources, edge-nft baseline). `--run` (typed confirmation; `--from N` resumes): revoke certs, `run.sh up -replace=...` with Day-0 SSH, `edge-day0.sh`, re-key edge-gw-b (stale peers removed), host-metrics, operator tunnel edit (manual pause, timed), close Day-0, converge, checks + RTO; stops are left out of the RTO. Run 2026-11-30: pass, RTO 987 s active (F-67, F-68). |
| `lab/verify/v04-check.sh` | V-04 `[hold|overflow|both]`: partition on edge-gw-a (tunnel to edge-gw-b by endpoint address + port, inner Site B prefixes; 15-min safety timer); monitor to-b down < 90 s with alive checks up, Alloy same PID/no OOM, drain after healing, partition log lines delivered. hold (6 min, production queue): Site B `SiteATelemetryStale`, every partition sample delivered late, memory per buffered sample projected to the full queue (< 1 GiB). overflow (6 min, 200-sample test queue, 3-min keepalive): earliest samples delivered, the rest lost after truncation, production queue restored. |
| `lab/verify/v05-check.sh` | V-05, 10 checks: `/tmp/canary` on each tenant pages `CanaryAuditWatch` and `CanaryYaraHit` under 60 s (measured 5-20 s), paging fields only. |
| `lab/verify/repo-check.sh` | 35 checks: snapshot and signatures, WAN path, one-way push incl. tampered push, serve side, clients incl. freshness drill. |
| `lab/verify/test-3.sh` | Test 3 on either host: operator path; outside path closed (A: from edge-gw-a's WAN, B: from the operator LAN); spoofed operator source from a temporary netns (veth `192.0.2.0/30`, removed afterwards) with a control connection, counted on `wg-oob` with `ETH_P_ALL`; RFC `msp_oob` table loaded temporarily, `proxmox-firewall` restarted, tables and steps 1-3 rechecked, guests on `vmbr0` compared; `vmbr0` forwarding, `nftables.service`, `br_netfilter`. Step 7 needs Site B's host plane. |
| `tofu/spike-site-b.tf` | `edge-gw-b` 8201 (platform, `tier-edge`) from template 8290: WAN `vmbr0` on the Site B LAN (`SITE_B_EDGE_WAN_ADDR`, router forwards `SITE_B_WG0_PORT`), trunk `vmbr90` `201;202;210`. WAN NIC firewall: in only the `wg0` port (+ Day-0 SSH from `OPERATOR_LAN_IP` while `edge_b_day0_ssh`); out the LAN gateway, DROP all private ranges, then public (F-25). Site B providers `site_b_tenant`/`site_b_platform` on `10.90.253.2`. The contract carries `wg0_port`/`wg0_endpoint` per edge gateway (additive, schema 1). |
| `lab/router/mikrotik-edge-gw-b.rsc.example` | dst-nat of `SITE_B_WG0_PORT` on the public address to edge-gw-b + LAN hairpin; filled copy gitignored. |
| `lab/edge-day0.sh` | `site-a`/`site-b` (Site B source `OPERATOR_LAN_IP`, drops the inventory's `wg0` bind for the WAN path). `site-a`: runs the playbook against the WAN address with `DAY0_SSH_SOURCE=OPERATOR_PUBLIC_IP` (needs `edge_day0_ssh=true` in Tofu first). `site-a --close`: re-runs it over `wg0` without the Day-0 rule. |
| `lab/verify/edge-day0-check.sh` | Both sites. Site B adds an active LAN-isolation test (edge-gw-b reaches router + internet, not the workstation or the PVE host; host-uplink frame count with router control). WAN `:22` closed from outside, SSH over `wg0` works, gateway sysctls/`wg0`/`msp-edge` policies, no WAN SSH rule, hypervisor WAN rules = `udp/51820` only. |
| `tofu/run.sh` | Wrapper (bash 3.2): `up` = plan the final state, apply only what it creates or replaces with `power_on=false` (new VMs stopped, firewalls first; running VMs untouched), then everything with `power_on=true`; flags reach all steps, `-auto-approve` only the applies; `up --dry-run` shows both phases and applies nothing; `init-passphrase` generates the state passphrase into the Keychain (`cloud-ref-tofu` / `state-passphrase`) without printing it; otherwise exports `TF_VAR_*` from `.env` (`SITE_A_NODE`, `SITE_A_VM_STORAGE`) and the Keychain (tokens, passphrase) and runs `tofu -chdir=tofu`. |
| `lab/verify/tofu-state-check.sh` | V-06 state half: state is an encrypted envelope without plaintext resources, no Keychain secret appears in it, wrong passphrase is refused, plan file is not a plain plan archive. |
| `lab/push-stage.sh` | Workstation runner (bash 3.2): `lab/push-stage.sh site-a\|site-b wg-oob\|status`. reads `.env` (incl. per-site port), copies the bootstrap script to `~/cloud-ref/` on the host over the existing SSH path, runs it as root (`sudo env …` for non-root users, `ssh -t` for the password prompt). |
| `lab/verify/wg-oob-check.sh` | Workstation check (bash 3.2): `site-a\|site-b`. Passes only if `https://10.90.253.x:8006/` returns 200 **and** SSH to the tunnel address answers with `pve-manager/9.*`. Writes `evidence/wg-oob-<site>-<timestamp>.json`. |
| `lab/workstation/render-wg-oob.sh` | Workstation (bash 3.2): reads `.env`, fetches each host's `wg-oob` public key over SSH, refuses tailnet/placeholder endpoints, writes gitignored `lab/workstation/wg-oob.conf` (no PrivateKey; the app keeps it). |
| `lab/workstation/wg-oob.conf.example` | Workstation tunnel template: `10.90.253.10/32`, peer per site with `AllowedIPs` `.1/32` / `.2/32`, keepalive 25. Site B peer commented until its stage runs; `10.90.252.0/24` joins Site B's AllowedIPs once the host plane exists. |
| `lab/router/mikrotik-wg-oob.rsc.example` | RouterOS 7 dst-nat on the **public address** (works from WAN and LAN) + hairpin masquerade from the LAN; public and host port are placeholders. |
| `lab/README.md` | Runbook for the `wg-oob` stage. |
| `.env.example` | `SITE_A_SSH`, `SITE_B_SSH`, `OPERATOR_WG_PUBKEY`, optional `SITE_A_WG_OOB_PORT` / `SITE_B_WG_OOB_PORT` (default 51821), `SITE_A_WG_ENDPOINT`, `SITE_B_WG_ENDPOINT` (real public IP:port, never a tailnet address). |
| `.gitignore` | `.env`, Tofu state/plans, filled-in `*.rsc` and workstation `*.conf`. |

Status (2026-11-28): `wg-oob` running on both hosts; `wg-oob-check` passes for both
(evidence in the local, gitignored `evidence/`); handshakes arrive from non-tailnet addresses. `firewall` applied
and confirmed on both sites with `FW_TAILSCALE_TEMP=1`. Stages now run over `wg-oob`
(`SITE_*_SSH` = tunnel addresses).

**Tailscale on the lab hosts is the operator's own environment, not part of the kit
(accepted lab deviation, 2026-11-28).** Both hosts stay on the operator's tailnet and keep
their `tailscale serve` domains (`https://<node>.<tailnet>.ts.net` → `localhost:8006`).
The kit neither depends on nor manages it: stages run over `wg-oob`, and the default
`FW_TAILSCALE_TEMP=1` leaves the tailnet path alone. INV-04 holds for the reference design;
in the lab it is waived for this pre-existing access path. Don't spend work on it unless asked;
`FW_TAILSCALE_TEMP=0` breaks the serve domains and needs the operator's go. shellcheck not yet run (not installed on the workstation).

**Lab findings (Site A), not yet acted on:**
- `pveproxy` was loopback-only behind `tailscale serve` (`https://<node>.<tailnet>.ts.net` →
  `localhost:8006`); the firewall stage keeps that path working through `ALLOW_FROM` loopback.
- `:22` is `dropbear`, `sshd` is on `:2223`; both were public, now closed except `:22` on `wg-oob`.
- `net.ipv4.conf.vmbr0.forwarding=1` (Tailscale `ts-postrouting` masquerade) and
  `rp_filter=2` (loose): both conflict with Test 3 step 5 and the spoof check; design finding.
- The host also runs non-lab guests (VM 104 `mailcow`, bridged on `vmbr0`, own 1:1 public IP).
  Host input rules don't touch it; probe its ports before and after any host firewall change.
- Site B sits behind the MikroTik on the operator's LAN; reaching it via its
  public endpoint from the LAN depends on the hairpin rule. Its `:8006`/`:22`/`:3128` were open
  to the whole LAN; now only `wg-oob` (and Tailscale until `tailscaled-off`).
- Site B had no `cluster.fw` (datacenter firewall off). VM 100 has `firewall=1` on its NIC but
  no `enable: 1` in `100.fw`, so its rules stay inactive; enabling that VM's firewall later
  activates them, and the nftables backend wants the VM restarted first.
- Same findings as Site A: `vmbr0` forwarding=1 (Tailscale), `rp_filter=2`.
- The Claude desktop app needs macOS Local Network permission to probe LAN hosts.

**Lab findings (edge-bootstrap):**
- The hoster delivers extra IPv4s either bridged (on-link in the host's /24, answered by the
  VM's own MAC: what edge-gw-a uses) or routed to the host's main IP (another block). A routed
  IP would put the host in edge-gw-a's WAN path, so it was not used. Because Site A forwards
  (Tailscale), packets for an unassigned routed IP bounce host <-> hoster gateway until TTL
  expiry; harmless, noted with the `vmbr0` forwarding finding.
- The macOS WireGuard app runs one tunnel at a time, so `wg0` peers share the `wg-oob` tunnel
  and the workstation key. macOS treats the tunnel as point-to-point and picks `10.90.253.10`
  as source even with `/24` addresses; edge gateways accept only `10.90.254.10` (cryptokey
  routing drops the rest after a successful handshake). The inventory binds SSH to
  `10.90.254.10` for `wg0` targets (`BindAddress`, and a binding `ProxyCommand` for hosts
  behind the gateway, since `ProxyJump` can't carry it).
- AlmaLinux's guest agent refuses `guest-exec`; checks run over SSH instead.
- AlmaLinux 10 `nftables.service` reloads as one transaction (`flush ruleset; include ...`)
  and its stop flushes the ruleset: Test 2's bad-reload and service-stopped cases rely on both.
- Replacing `/etc/unbound/unbound.conf` drops the stock `chroot: ""`; unbound then chroots and
  fails `Type=notify` (`sd_notify failed /run/systemd/notify`). The template sets it again.
  `/etc/chrony.d` does not exist by default on AlmaLinux 10.

**Lab findings (Test 2):**
- Destroying a VM in PVE deletes its `/etc/pve/firewall/<vmid>.fw` *and* the ACLs on
  `/vms/<vmid>`. Consequences: (1) a `-replace` of a VM left OpenTofu believing its firewall
  still existed, so the new VM would have booted unfiltered (E-02 again); `vm-firewall` now
  replaces set, rules and options with the VM (`replace_triggered_by` on a `terraform_data`
  keyed to the NIC MAC; introduced with a targeted apply so live firewalls weren't replaced).
  (2) Rebuilding the probe removed the probe token's only permission until the `tokens` stage
  ran again: re-run `tokens` after recreating any VM with a VM-path ACL.
- A hard stop during cloud-init's first boot left the probe's freshly written
  `cloud-init-eth0.nmconnection` at 0 bytes (XFS), and cloud-init never rewrites network
  config for a known instance: the probe had no IPv4 on every later boot. Drills now use ACPI
  shutdown (`status/shutdown`, `forceStop` after 90 s) and let the guest finish booting first.
- PVE copies the host's DNS search domain (the operator's tailnet) into guests' cloud-init.
  `dns.domain = "msp.internal"` is set on all three spike VMs (edge-gw-a on 2026-11-29: new SSH
  host keys, refreshed over `wg0`, whose peer key stayed the same).
- NetworkManager 1.58 reset `ip_forward` to 0 at boot after the forward gate had run (RFC F-20).
  Fixed: NM `ipv4.forwarding=3`, gate `After=NetworkManager.service network-online.target`,
  `edge-gw.yml` restarts the gate if forwarding is off, Test 2 case 7e = clean reboot.
- Any cloud-init change on a running VM: the provider reboots it, cloud-init sees a new
  instance and regenerates the SSH host keys; `known_hosts` must be updated
  (`ssh-keygen -R <address>`). cloud-init also writes the VM's own FQDN to `/etc/hosts`, so
  DNS checks query the gateway directly instead of using `getent`.
- With the gateway's ruleset flushed by hand (R-03) and before the flush watchdog existed, the
  probe's packets were forwarded out of edge-gw-a's `eth0` but never reached the host uplink:
  the WAN NIC's hypervisor ipfilter (`185.x` source only) contained it. The watchdog (2026-11-29)
  now closes forwarding within 10 s; Test 2 7d checks both flush and table delete.

**Lab findings (Site B base, 2026-11-29):**
- Site B's `/etc/network/interfaces` lacked `source /etc/network/interfaces.d/*`, so the SDN
  VNet never came up (RFC F-24); the `sdn` stage now adds it under its guard.
- edge-gw-b sits on the operator's LAN (`192.168.88.0/24`, address in `.env`) behind the
  MikroTik; the router forwards `SITE_B_WG0_PORT` (51822) to it with a hairpin, next to the
  `wg-oob` forward (51821) to the host. Its WAN firewall keeps it off the home LAN (F-25).
- The inter-site `wg0` link came up before the router forward existed: edge-gw-b dials out
  and keepalive 25 holds the NAT mapping. The forward is still needed for the operator and
  for edge-gw-a to reach b first after the mapping expires.
- `bootstrap-edge.yml`'s final state check had a Jinja newline bug that only bit on a first
  Day-0 (two tests on one line); fixed.
- `tofu/run.sh up` used to stop every running VM in its `power_on=false` phase. Fixed
  2026-11-29: phase 1 targets only what the final plan creates or replaces (`up --dry-run`
  shows it; a replace dry-run lists exactly the VM and its firewall resources).
- Site B's `startup` stage put edge-gw-b first; the operator's auto-start VMs there start
  about 45 s later after a host reboot (same trade-off as mailcow on Site A).

**Lab findings (Site B host plane, 2026-11-29):**
- Host plane runs: `vmbr91`, `apt-cacher-ng`, `msp_oob`, pbs-b, audit-sink-b; E-01 tested
  (Test 3 step 7 in `hostplane-check.sh`). The workstation tunnel routes `10.90.252.20/32`
  (pbs-b UI) via Site B; the macOS app deactivates the tunnel while editing it.
- RFC F-26..F-35: unsigned Debian cloud image; missing libgcrypt silently disables FSS;
  `wg-oob` restart drops `msp-oob` forwarding; upload history flood; cache served Ubuntu;
  journal-remote sealing unusable (late entries) → hosts seal their own journals; uploader and
  sink gave up after outages; ifupdown2 forces bridge forwarding on every reload.
- Leftovers kept, not deleted: `/var/lib/cloud-ref/journal-remote-quarantine-f32/` on audit-sink-b
  (10 remote journal copies from the sink-sealing attempts) and Keychain `cloud-ref-fss /
  site-b/audit-sink-b` (the abandoned sink key). Both safe for the operator to remove.
- Test 3 step 4 on Site B now tests the production `msp_oob` instead of loading and deleting a
  temporary one (which would have removed E-01 routing).
- DR restore (2026-11-30, card v08-restore): Site B's tenant-A token has `DatastoreReader` on
  tenant A's namespace (PBS shows `DatastoreBackup` tokens only their own groups); Site A's key
  comes from escrow per restore (temporary storage `pbs-dr-tenant-a`, removed afterwards).
  Remote `bash -s` scripts that read a secret: send `read -r k` before the secret line; values
  with spaces in a `VAR=` preamble need quotes.
- Evidence runner (2026-11-30): runs from LaunchAgents without a shell's SSH agent; site-b's root
  key comes from the agent, so run.sh takes launchd's `SSH_AUTH_SOCK` and runs
  `ssh-add --apple-load-keychain`. Drills that compare Healthchecks states ignore `cloud-ref-evidence`.
- PBS operator login: `operator@pbs` since 2026-11-30 (pbs-operator); tokens and namespaces
  come with `pbs-keys`.

**Lab findings (V-07 run, 2026-11-30):**
- edge-gw-a rebuilt for real: certificates revoked, VM + WAN firewall replaced (pinned MAC), new wg0
  key after 162 s, peers re-keyed (old key gone from edge-gw-b and pve-site-a), operator tunnel
  edited by hand, Day-0 closed, converged in 282 s; all checks pass; RTO 987 s active.
- RFC F-67: the drill's wg0 ping check could never pass (the gateway answers no operator ping;
  macOS sends from 10.90.253.10); SSH over wg0 now. F-68: Test 2 counted replies to the DMZ health
  checks, edge-day0-check missed the ingress rule, the revocation check read the wrong line.

**Lab findings (v07 prep, 2026-11-30):**
- RFC F-65 (`run.sh up` passed `-replace` to phase 2 too; now plan + phase 1 only), F-66 (pinned
  WAN MAC no longer recreates edge-gw-a's WAN firewall with the VM; the rebuild replaces the
  module's `terraform_data.instance` explicitly).
- `bootstrap-edge.yml` removes wg0 peers whose key is not in the rendered `wg0.conf` (with `wg
  set ... remove`, never syncconf); tested on edge-gw-b with a throwaway peer.

**Lab findings (dmz-ingress-site-b, 2026-11-30):**
- RFC F-62 (nginx reload could not rebind to the port-only listen; now verified by socket), F-63
  (HAProxy health checks for fail-fast), F-64 (stale router forwards; reset TTL one hop beyond the
  router's ping TTL pointed at a LAN host).
- nginx `$hostname` is the FQDN (`tenant-a-app-01.msp.internal`): checks compare the first label.
- The ntfy box has no tcpdump; edge-gw-a works as an external vantage point with captures.

**Lab findings (dmz-ingress, 2026-11-30):**
- RFC F-61: `repo.yml -e sync=true` on a promotion day rebuilt the snapshot dir prod pointed at
  (content + approval gone); repo-serve-a refused the push, clients kept the approved tree. The sync
  now refuses to replace prod's snapshot; re-approve with `promote.sh staging` when needed.
- The proxy's own hypervisor firewall (output DROP) stops its WAN attempts before edge-gw-a, so the
  gateway's `vlan102_to_wan` counter cannot rise from it; the drill asserts the counter unchanged and
  the drop rule loaded (no firewall-less probe on VLAN 102).
- lego 5.8 (Homebrew) with `--csr`, `--account-id` (no email), `--dns.resolvers 9.9.9.9:53`; issued
  in under a minute each. haproxy 3.0 is in AppStream; `haproxy_connect_any` set; the C2 TLS frontend
  sits on an abstract socket (no extra port). Prometheus 3 rules group `ingress`.

**Lab findings (repo-split, 2026-11-29):**
- RFC F-41 (AlmaLinux mirrorlist hands out HTTP mirrors; `?protocol=https`), F-42 (Smallstep
  RPMs unsigned: `extras` repo with signed metadata). `dnf makecache` needs `-y` to import the
  Ansible-supplied keys non-interactively. nginx on EL10: `limit_except` only inside `location`;
  `tar` keeps the sender's 0750 dir modes, so the receive script makes the tree world-readable.
- edge-gw-a now forwards for the first time (repo-sync-a out, tenants to the mirror); Test 2
  isolation still passes.

**Lab findings (pki-split, 2026-11-29):**
- First real `tofu/run.sh up` after the fix: phase 1 created only ca-a/ca-b and their firewalls;
  no running VM restarted. Platform VMs are on `vmbr90` with a VLAN tag (like the probe).
- RFC F-39 (Sigstore identity is Smallstep's shared workflow), F-40 (step JSON misreports
  name-constraint criticality). `dnf` with local RPMs still wants repo metadata without
  `disablerepo: "*"` (no egress). Ansible free-form `shell` breaks on an apostrophe in a comment.
- The PKI working files (`lab/workstation/pki/`: pushed RPMs, CSRs) are gitignored.

**Lab findings (v03-v05, 2026-11-29):**
- Alertmanager comes from EPEL as `prometheus-alertmanager` (args in `/etc/default/...`, config
  `/etc/prometheus/alertmanager.yml`). Listing ruler rules needs `ruler.enable_api` (loopback).
- Deletion with 1 m cancel period + 1 m compactor took 85-204 s: drills must retry.
- Two corpus negatives embed a test value inside a longer hex ID on purpose; raw-value checks
  exclude them. Test 2's capture excludes the tenant's permitted flows (mirror, CA, receivers).

**Lab findings (obs-metrics, 2026-11-30):**
- RFC F-50: Alloy's remote write bridges a partition from its WAL only until `max_keepalive_time`;
  after that everything not in the in-memory queue is lost, newest included. Queue sized (2 x
  45,000, ~67 MiB) and keepalive 45 m. F-51: the operator and edge-gw-b share one public address,
  so partition drills match edge-gw-b's endpoint port. F-52: the operator's Healthchecks grace is
  10 min (silent site pages after up to 11 min; partitions page at once via `/fail`).
- Prometheus 3.15 (EPEL) and Grafana 13 (Grafana repo) come from the mirror; Grafana's
  `$__file{}` admin password only applies at first start (rotation: `grafana cli admin
  reset-admin-password --password-from-stdin`). Ansible's default (YAML) callback prints a
  `slurp`ed file's content: use the JSON callback for secrets (the Grafana password leaked into
  the session once and was rotated).
- nft: a chain's closing brace needs its own line; `fwd`/`out` are reserved chain names.
- Alloy's `samples_in_total` stays 0: the WAL counter is
  `prometheus_remote_write_wal_samples_appended_total`. Lab rate ~33 samples/s, ~26 B/sample on the wire.
- Never edit a running drill script: bash reads it as it goes (an empty evidence file once).

**Lab findings (metrics-coverage, 2026-11-30):**
- RFC F-53: Alloy's systemd collector pushed agents to their 192 MiB cap; the ~200 MB binary's
  page cache counts against it and got evicted, scrapes failed silently ("context canceled"),
  up to 90 % loss. Units now come from a textfile script. F-54: `/etc/cloud-ref` was 0700 on
  CAs/gateways; `pki.yml` sets 0711.
- repo-serve-a had no path to ca-a:443 (never had a certificate); added. ca-b can't load its
  upstream base repos (no egress): Alloy installs with `--disablerepo='*' --enablerepo=cloud-ref-grafana`.
- `bootstrap-edge.yml` needs `.env` in the environment (`set -a; . ./.env`); it now leaves wg0-plane
  far ends (edgeb_to_repo) out of AllowedIPs (already the peer's own address).

**Lab findings (hostplane-metrics, 2026-11-30):**
- RFC F-55: Debian auto-started the node exporter on `[::]:9100` (tailscale0 open) before the stage
  bound it; stopped within minutes, installs now block starts (`policy-rc.d`).
- pve-site-a's `/boot` (separate 451 MB ext4, legacy BIOS + GRUB) was full with three kernels:
  the 7.0.14-30 initramfs could not be rebuilt and dpkg stayed half-configured. Resolved
  2026-11-30 (operator's OK): purged proxmox-kernel-6.8.12-18 and old pve-kernel-5.x configs;
  135 MB free, 7.0.14-30 initramfs rebuilt (same boot modules as 7.0.14-19), GRUB defaults to
  7.0.14-30 with 7.0.14-19 as fallback; not rebooted. Two kernels fit; a third needs a purge first.
- RFC F-56: tenant-b's running auditd had lost `log_group = alloy`: each rotation made a root-only
  audit.log (Alloy: permission denied) until the next `obs.yml`; ~15 min of tenant B audit events
  missed the pipeline. `obs.yml` now HUPs auditd when the active log lacks the group.
- The pager sink is a systemd dynamic user: the pinned ntfy certificate must reach it as a
  credential like the token (`/etc/cloud-ref/ntfy` is root 0700; curl exit 77 otherwise). The
  playbook's sink post-check (empty notification) can't see that; the probe did (cloud-ref-paging red).
- RFC F-60 (resolved 2026-11-30, card fss-rotation): systemd 257's journald writes a repeated
  same-epoch tag when it closes a sealed file mid-interval; `journalctl --verify` rejects it
  (SEALED_CONTINUOUS, systemd#28886). `hostplane-check` verifies closed files only and accepts
  exactly that case (N vs N on the last tag, all earlier tags OK), plus an entry-by-entry
  comparison with audit-sink-b (per host file `remote-<sender>.journal`: a merged `-D` query
  returned one host or the other depending on the fields). `fss-check.sh` rotates both hosts
  and proves a one-byte-tampered copy is still rejected.
- Temp-file-and-rename edits drop the executable bit: `chmod +x` afterwards (git shows mode changes).
- A Python edit `open(p, 'w').write(open(p).read())` truncates before reading: it emptied
  `bootstrap-pve-host.sh` once (restored from Git, edits reapplied). Edit scripts write a
  temp file and rename.
- RFC F-58: ntfy.sh's per-address daily quota ran out (drills + probe + alerts from Site B's one
  address): 429, no pages; replaced by the self-hosted ntfy. The box runs Docker and the
  operator's Komodo agent (`periphery`): ntfy runs natively, Debian's package user is `_ntfy`.
- RFC F-57: a curl to ntfy.sh hung in CLOSE-WAIT past `-m 10` and blocked the single-threaded pager
  sink (no page for minutes, probe blind); sink now threaded with a 30-s kill. `obs.yml` validates
  the Python templates and requires the sink to answer. `pkill -f <pattern>` over Ansible also
  matches its own shell: use the PID.
- With `pipefail`, `curl | grep -q` fails on SIGPIPE: read the page into a variable first.
  Debian host-plane VMs use `systemd-timesyncd`, not chrony.

**Lab findings (sec-receivers, 2026-11-29):**
- RFC F-44: `wg syncconf` / `systemctl reload wg-quick@wg0` with our key-less `wg0.conf` removed the
  interface key and cut `wg0` on both gateways (Ansible hung); recovered by `qm reboot` of each
  gateway. Never reload wg0; `bootstrap-edge.yml` uses `wg set ... allowed-ips` and checks the key.
- RFC F-45..F-49: `loki.relabel` drops entries with no labels; the OTLP→Loki line is JSON (unwrap
  before regex); auditd EXECVE argument gaps and hex fields; `log_group` needs a HUP, `audit-rules`
  is its own package on EL10; Grafana repo needs `--arch`, new repos need `dnf -y`.
- yara is in AlmaLinux 10 AppStream (EPEL not needed for it). Alloy's TLS attribute for an OTLP
  client is `server_name`. An Ansible run on a tenant produces bursts of execve records (by design).
- The drill's forged push shows the R-04 residual: a pipeline cert writes any labels, but only
  under its own tenant's OrgID.

**Lab findings (reenroll, 2026-11-29):**
- RFC F-43: renewing at 2/3 of 7 days left only 56 h of CA-outage tolerance; renewal now
  starts below 6 days. `step ca renew` on a revoked certificate only says "unauthorized"; the
  CA's log names `certificate has been revoked`. step-ca's minimum leaf is 5 minutes (drill).
- `step ca revoke` has no provisioner flags: it takes a revoke token (`step ca token <serial>
  --revoke`). Re-run `pki.yml` after adding inventory hosts (policy lists the names).

**Lab findings (pbs-keys, 2026-11-29):**
- pbs-b serves tenant namespaces; Site A backs up tenant-a-app-01 daily at 02:30 to
  `pbs-tenant-a` (first full backup over `wg-oob`: 23 s). Keys only in the Keychain
  (`cloud-ref-pbs-key`): losing the workstation and Site A together loses the backups' keys (ASM-06).
- RFC F-36..F-38: PBS CLI panic (API used instead); unencrypted client log (accepted);
  Site A had no `storage.cfg` (first write kept `local`).
- PBS token rotation and the operator login: done 2026-11-30 (card pbs-token-rotation, RFC F-59:
  PBS takes passwords only as arguments; `shadow.json` is keyed by name without realm). V-08
  restore on Site B stays v0.2.

**Lab findings (Test 3):**
- **Spoofed operator source is accepted on both hosts.** `proxmox-firewall`'s built-in
  `tcp dport { 22, 3128, 5900-5999, 8006 } jump accept-management` accepts the `management`
  IPSet (= `10.90.253.10`) on *any* interface; with `rp_filter=2` (loose) a SYN from
  `10.90.253.10` arriving on a non-`wg-oob` interface is answered (8 SYN-ACKs into the tunnel
  in the test). Blind only (no handshake completes for the sender), but it contradicts E-01's
  interface binding. The host.fw rules (`-i wg-oob`) are correct but redundant to the built-in.
  **Fixed 2026-11-28 (operator decision):** the `firewall` stage sets `local_network` and the
  `management` IPSet to `127.0.0.1`, so the built-in matches only loopback (`tailscale serve`
  still works via localhost) and the operator gets in only through the `-i wg-oob` host.fw
  rules. Test 3's spoof step now passes on both hosts (with its control). `rp_filter` stays 2.
- `net.ipv4.conf.vmbr0.forwarding=1` on both hosts (A: `/etc/sysctl.d/99-local.conf`; B: no
  sysctl file, set at runtime). Contradicts "vmbr0 never forwards".
- `proxmox-firewall` restarts leave a foreign `inet msp_oob` table alone (coexistence holds).
- On the WireGuard interface an `AF_PACKET` socket bound to `ETH_P_IP` sees only incoming
  packets; outgoing ones need `ETH_P_ALL`. The first spoof run reported a false 0 until a
  control connection showed the capture was blind.
- `bc` is not installed on PVE 9.3.

**Lab findings (tokens, PVE 9.3):**
- `GET /nodes/<node>/network` and `GET /cluster/options` answer any authenticated token with
  200 and a filtered view (physical NIC names; `allowed-tags`/`token-policy`), not 403 as
  Test 1 assumed. Test 1 now asserts no addresses, bridges or other options leak.
- PVE 9.3 pools hold only VMs and storage, not SDN zones or VNets: the tenant boundary on
  networks is the ACL on `/sdn/zones/cloudref/<vnet>` (the RFC's "VNets as pool members" is
  not possible).
- SDN-generated VNet bridges (`vnetta`, `vnettb`) carry an IPv6 link-local address on the
  host, so the host is present on tenant VLANs. Accepted 2026-11-28 as input-only exposure,
  **superseded 2026-11-29 (RFC F-22):** with Site A's global forwarding the address is also a
  next hop; the probe sent spoofed-source IPv6 out of the host uplink through it. The `sdn`
  stage now writes `/etc/sysctl.d/90-cloud-ref-guest-nets.conf` (IPv6 off, IPv4 forwarding off
  on `vmbr90` + kit VNets; udev reapplies it when a bridge is recreated, verified with a dummy
  interface); `sdn-check` and Test 2 step 6 (`host_router`) verify it.
- `SDN.Use` on `/sdn/zones/localnetwork/<bridge>` (needed to attach a NIC) also exposes that
  bridge's full config (addresses, gateway, ports) in the network listing; removing
  `SDN.Audit` does not change it. Affects `tofu-platform` for `vmbr0` and `vmbr90`. **Accepted** (operator, 2026-11-28: bridge
  configs are not secret); `tokens-check` allows exactly the bridges a token may attach.
- The tenant token's `VM.Config.Network` can set `firewall=0` on its own VMs' NICs and edit
  their firewall options. Acceptable in the fully managed model (the MSP runs Tofu), but it
  means the hypervisor layer of INV-05 is only as strong as the tenant Tofu code. Test 1 should
  add a policy check on the plan.

### Running the wg-oob stage
1. `cp .env.example .env`; set `SITE_A_SSH`, `SITE_B_SSH`.
2. WireGuard app → *Add Empty Tunnel* `wg-oob`; public key → `OPERATOR_WG_PUBKEY`.
3. `lab/push-stage.sh site-a wg-oob`, then `site-b`; note each printed host key.
4. Forward the wg-oob port for the host behind the MikroTik; fill the tunnel peers; activate.
5. `lab/verify/wg-oob-check.sh site-a` (and `site-b`). Tailscale stays until both pass.

---

## 10. Planned repo layout (from the RFC)

- `lab/bootstrap-pve-host.sh`: grows stages: `firewall` (split above), `tokens` (policy, roles,
  users, tokens, ACLs), `sdn` (VLAN zone on `vmbr90`, VNets guarded by ACLs; pools cannot hold VNets), `template`
  (ASM-01 check, AlmaLinux 10 GenericCloud → `tmpl-almalinux-10` in the VMID range),
  later `host-plane` (Site B: `vmbr91`, `msp_oob`, apt-cacher-ng, journal upload).
- OpenTofu: aliased `bpg/proxmox` providers (`site_a`, `site_b`) against the `wg-oob` endpoints,
  API tokens only, `encryption` with `pbkdf2` + `aes_gcm`, `enforced = true` for state and plan,
  minimal cloud-init (static IP, hostname, Ansible SSH pubkey), VMID validation, typed
  `topology_contract` JSON output.
- `config/inventory/tofu_inventory.py`: reads `tofu output -json topology_contract`, checks
  `schema_version`, builds `site_*`, `role_*`, `tenant_*`, `dataclass_*` groups, adds ProxyJump.
- `playbooks/bootstrap-edge.yml`, `playbooks/site.yml`, `playbooks/verify-failure-modes.yml`.
- `evidence/` for drill output (local only, gitignored).

---

## 11. Tracking: board and docs (claude.ai artifacts)

- **Kanban board:** https://claude.ai/artifact/UReDGdfRECBVkisiGD3ZhJ
  Shared database collection `cards`; one document per card. Fields: `title`, `ref`, `column`
  (`backlog` | `todo` | `doing` | `done`), `milestone` (`Sprint 1` | `Sprint 2` | `v0.2`), `area`,
  `detail`, `order` (number, ascending within a column), `created`, `updated` (ISO).
  Update with the `ArtifactData` tool (`update`, `collection: "cards"`, `doc_id`, pinned `if_version`).
- **Spike plan doc (Rev 1.2.1 errata, firewall split, test procedures):**
  https://claude.ai/artifact/VXwF9cBPW3U5zQHGSLBoL9 (historical; folded into `docs/rfc-001.md` Rev 1.3)

### Board state at handoff
- **In progress:** `wg-oob-site-a`: Bring up wg-oob on both hosts (stage written, not yet run).
- **To do (Sprint 1, in order):** `pve-fw-split` host firewall split (E-01) · `tailscaled-off`
  (INV-04) · `tokens-acls` (INV-02) · `sdn-vnets` (INV-05) · `template` (ASM-01) · `env-provider`
  .env.example + provider config (NG-04) · `spike-vms` main/variables/outputs for 3 VMs (E-03) ·
  `vm-fw-module` ipfilter-net0 module (E-02) · `inventory` tofu_inventory.py (DEC-04) ·
  `edge-bootstrap` Day-0 SSH path + bootstrap-edge.yml · `edge-nft` atomic ruleset + forward gate
  (R-03) · `test-1` · `test-2` · `test-3` · `evidence-json` (INV-06) · `rfc-merge` fold errata into RFC.
- **Backlog (Sprint 2):** `site-b-hostplane` (S-01) · `pbs-keys` · `pki-split` (S-02) · `reenroll` ·
  `repo-split` (R-02) · `sec-receivers` · `regex-corpus` (T6) · `v03-v05` · `flush-watchdog` (R-03) ·
  `token-rotation` · `startup-delays`.
- **Backlog (v0.2):** `dmz-ingress` (S-03) · `v08-restore` · `evidence-runner` (DORA Art. 25).
- **Done:** `e01-locked` (vmbr91 + audit-sink-b) · `spike-plan` · `naming` (repo `private-cloud-reference`, handle `cloud-ref`).

---

## 12. Review history and status ledger

The RFC went through v1.0 → v1.1 → Rev 1.2 → Rev 1.2.1 with adversarial review.

**v1.0 findings → v1.1:** R-01 single host + no backups (lab reclassification, pbs-b, FMEA-00);
R-02 alloy-gw-a + Squid + LAN exposure (repo split, per-tenant receivers, RFC1918 drop);
R-03 single-layer fail-open (atomic nft, forward gate, hypervisor firewall); R-04 Loki trusts
`X-Scope-OrgID` (mTLS write-only proxy); R-05 host Tailscale (wg-oob). Day-0/1 defects fixed:
port/IP collisions (single `wg0`), DNS/NTP, Site B alert/patch path, dnf mirrorlists, Alloy CN
extraction, PII alert in Loki ruler, trace/metric redaction, IPAM, V-05 sensor, EL10/PVE claims.
Tensions T1–T6 (gateway RTO, watchdog, PKI cliff, regex ceiling, Tailscale, proxy) resolved or deferred.

**v1.1 findings → Rev 1.2:** S-01 hosts had no route to pbs-b/obs-core-b + PBS key custody;
S-02 Site B depended on Site A's CA and mirror; S-03 north-south ingress undefined. Fixes that bit
back: 90-day token cliff, clamd too big (dropped for yara), allowlist ate V-05 alerts (separate
pipeline), repo mirror was the new Squid (split), IBAN regex over-redacted, Nginx needed per-tenant
certs, watchdog payload, drills that couldn't pass (two-layer counters, Loki deletion timing,
V-07 path), INV-02 scope.

**Rev 1.2 → 1.2.1 errata:** E-01 `vmbr91` + dedicated `audit-sink-b` (no dual-homed VMs);
E-02 explicit `ipfilter-net0` sets; E-03 permanent powered-off probe. Then: firewall split
(multi-table nftables semantics; Debian `flush ruleset` trap), journal-remote over WireGuard with
FSS, apt-cacher-ng instead of `vmbr91` → WAN (keeps `vmbr0` non-forwarding), forward gate needs
`ExecStop` + `BindsTo`, manual-flush gap recorded.

| Ref | Status |
| --- | --- |
| S-01 | Resolved (path/keys, E-01) · Accepted (pbs-b co-located on pve-site-b in lab) |
| S-02 | Resolved (ca-a/ca-b) · Accepted (Site B patches from Site A in lab) |
| S-03 | Resolved (fully managed model) · Deferred (DMZ to v0.2) |
| R-01 | Accepted (1 host/site) · Mitigated (pbs-b) · Deferred (V-08) |
| R-02 | Resolved (repo split, per-tenant receivers, drop set) |
| R-03 | Resolved · flush watchdog (2026-11-29), residual window ≤ 10 s |
| R-04 | Mitigated (per-tenant certs, loopback backends; gateway-root forge risk documented) |
| R-05 | Resolved (wg-oob) · Accepted (lab hosts keep the operator's own Tailscale + `serve`; not part of the kit) |
| T1, T4, T5, T6 | Resolved; scheduled evidence runner deferred to v0.2 |

Production prerequisites and scaling seams: RFC section 11 (lab constraint vs. production table).
Seams: (1) the tenant ceiling is the CA name-constrained /19 per site (A 10.90.96.0/19 = VLANs 96-127,
B 10.90.192.0/19 = 192-223), not the VLAN-ID cap: at stride 10 Site B holds only 210/220 (at the
ceiling), stride 1 gives 25 (A) / 21 (B DR); more = re-issue both intermediates; (2) per-tenant facts
in hand-kept lists -> one tenants file (the operator tunnel carries no tenant routes; inter-site
AllowedIPs stay per-flow /32 on purpose); (3) alloy-gw-a is one failure domain -> shard by data class
or cohort; (4) one OpenTofu root -> per-site and per-tenant roots with locking.

---

## 13. Next steps

1. ~~`wg-oob` on both hosts~~ (done 2026-11-28).
2. ~~`firewall` stage on both hosts~~ (done 2026-11-28); next: Test 3 steps 1–3 and 5–6 on both.
   `tokens` stage on Site A (done 2026-11-28).
   `sdn` stage on Site A (done 2026-11-28).
   `template` stage on Site A (done 2026-11-28: AlmaLinux 10.3, 20261116.0, `x86-64-v3`).
   `env-provider` (done 2026-11-28): OpenTofu 1.13.10 on the workstation, providers + enforced
   encryption, smoke test and V-06 state check pass. The lock file has darwin_arm64 hashes only;
   add others with `tofu providers lock -platform=...` if another machine runs it.
   `vm-fw-module` + `spike-vms` (2026-11-28): phase 1 applied on Site A (3 VMs stopped, tenant
   firewall in place, no drift). Phase 2 (`power_on=true`) starts edge-gw-a and tenant-a-app-01.
   edge-gw-a's WAN NIC stays link-down until it has its own public IP (operator decision).
   `inventory` (2026-11-28): contract output applied (outputs only); `ansible-inventory --graph`
   shows site/role/tenant/dataclass groups.
   `edge-bootstrap` (2026-11-28): edge-gw-a has its own bridged public IPv4 on `vmbr0`
   (`SITE_A_EDGE_WAN_ADDR`, hypervisor firewall: ipfilter + `udp/51820` only). Day-0 ran over a
   temporary SSH allow from the operator's public IP (`edge_day0_ssh`), then was closed in both
   the edge filter and the hypervisor firewall; Ansible reaches edge-gw-a over `wg0` via the
   inventory. `edge-day0-check` passes 12/12.
   `edge-nft` (2026-11-28): `edge-gw.yml` applied to edge-gw-a over `wg0`; idempotent re-run
   `changed=0`; `edge-nft-check` 17/17; a Day-0 re-run leaves it intact. Fail-closed cases and
   isolation drills are Test 2.
   `test-1` (2026-11-28): `tokens-check` (pre-VM) and `test-1.sh` (VM level, 28 checks) pass on
   Site A; all four VM digests unchanged; the probe drill left no Tofu drift. The RFC's
   "token without expiry rejected" case is `tokens-check`'s `policy.*` checks.
   `test-2` (2026-11-28): isolation 39/39 and fail-closed 34/34 on Site A; all other checks pass
   afterwards, no drift. Step 4 (2026-11-29): ten-cycle first-boot loop 122/122; tenant VMs now set
   `upgrade = false` (PVE's first-boot `dnf upgrade` can't reach anything, RFC F-21).
   `test-3` (2026-11-28) on both hosts: operator path, closed outside path, `msp_oob` coexistence
   across a `proxmox-firewall` restart and guests on `vmbr0` all pass. The spoofed-operator
   finding is fixed (built-in management narrowed to loopback); the only remaining failure is
   `vmbr0` forwarding = 1 on both hosts: **accepted 2026-11-29 (F-18, ASM-08)**. Site A's
   global forwarding + proxy NDP (`/etc/sysctl.d/99-local.conf`) carries mailcow's outbound
   IPv4 and routed IPv6, so never turn it off; Site B's is runtime-only and unused. Its one
   kit consequence was F-22 (fixed, above). Site B gets the same sysctl file with its `sdn` stage.
3. ~~`tailscaled-off`~~: closed as an accepted lab deviation (operator's own tailnet).
   Next: `tokens`, `sdn`, `template` stages.
4. OpenTofu skeleton for the 3 spike VMs + ipfilter module + inventory script; edge-gw-a Day-0
   path and `bootstrap-edge.yml` with the atomic ruleset and forward gate.
5. ~~Tests 1 and 2 with evidence JSON; fold results and errata into RFC-001~~ (`rfc-merge`, done
   2026-11-28: `docs/rfc-001.md` Rev 1.3, findings F-01..F-19, open items in its section 10).
