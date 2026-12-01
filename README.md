# private-cloud-reference

[![ci](https://github.com/lcmaerz/private-cloud-reference/actions/workflows/ci.yml/badge.svg)](https://github.com/lcmaerz/private-cloud-reference/actions/workflows/ci.yml)

A reference architecture for regulated European MSPs (50-500 VMs, 2-20 tenants) and for internal platform
teams at banks and insurers moving off VMware: two shared-nothing Proxmox VE sites, built entirely from
code. What sets it apart from a conventional hand-run Proxmox stack is policy as data with a continuous
evidence pipeline: every control has an executable drill that writes timestamped, signed evidence. Five-year
cost and risk against VCF and a conventional Proxmox stack: [TCO and risk comparison](docs/tco-risk-comparison.md).

Lab substrate, production patterns: one host per site here, three-node clusters in production. The design
is [RFC-001](docs/rfc-001.md); what each lab constraint becomes in production is in
[RFC-001 section 11](docs/rfc-001.md#11-lab-scope-and-production-graduation).

> **Scope and provenance:** This is an independent reference architecture codifying patterns for regulated
> VMware-exit and sovereign private-cloud platforms. Built from scratch on the author's own lab hardware, it
> contains no proprietary code, configuration, or data from any employer or client.

## Topology

![Topology: two sites side by side; the operator reaches the hypervisors over wg-oob and the edge gateways over wg0; public 443 enters each edge gateway; Site A's hypervisor sends backups and journals to Site B's host plane; both sites report to a dead-man monitor in a third location](docs/topology.svg)

Planes: hypervisor management (`wg-oob`, operator only), guest administration and inter-site traffic
(`wg0` on the edge gateways), and the Site B host plane (`vmbr91`: backups and the off-host audit copy).
Tenants carry a data class from C1 (public) to C4 (strictly confidential); the lab runs a C3 tenant
(confidential: only allowlisted log fields leave it, and its TLS ends on its own VM) and a C2 tenant
(internal). Tenants have no SSH, hypervisor or VPN access; the operating model is fully managed.

## Verified results

As of 2026-11-30. Every number below comes from a drill run against the lab; the drills live in
`lab/verify/`.

| Drill | Control | Result |
| --- | --- | --- |
| V‑01/⁠V‑02 | Tenant egress and cross-tenant isolation, two layers tested separately | Isolation and fail-closed drills pass: hypervisor layer stops the tenant before the gateway (zero frames), gateway layer counts every drop |
| V-03 | PII scrubbing and write-only log access | C3 logs keep 5 allowlisted fields; 11 redaction patterns pass a 134-check corpus, including must-not-match cases and mutants |
| V-04 | WAN partition between the sites | Dead-man reports the partition after 46-50 s (target < 90 s); the buffered backlog is delivered after healing |
| V-05 | Detection pipeline canary | auditd and yara canaries page in 5-20 s (target < 60 s) |
| V-06 | State and package hygiene | OpenTofu state and plans are ciphertext; tenants patch only from a signed, four-eyes-promoted mirror |
| V-07 | Edge gateway rebuild after assumed compromise | 16.5 min active rebuild (excludes stops for a drill defect): certificates revoked, new keys, every peer re-keyed; isolation, ingress and metrics drills pass again |
| V-08 | Cross-site restore with escrowed keys | 37 s from restore start to a booted VM for a thin 10 GiB lab disk; integrity checked before boot; the wrong key is refused. Planning RTO: about 15 min + dataset size / WAN throughput |
| V-09 | Public ingress, TLS passthrough for C3 | 41 checks from the internet: the tenant's key exists only on the tenant VM |
| V-10 | Operator-triggered failover to Site B | Both tenants restored and serving through Site B in 108 s; the public DNS switch is not included (clients follow within its 1 h TTL) |

Where the lab disproved the design, and what changed: the lab findings in
[RFC section 9](docs/rfc-001.md#9-lab-findings-and-resolutions). 20 suites run daily and 15 weekly from a
scheduler; each run is signed and appended to a hash-chained manifest on the off-host audit sink (altering
an earlier entry breaks every later one), and a missed run pages.

## Regulatory alignment

An MSP is not itself a DORA financial entity, and FINMA Circ. 2018/3 binds the institution that
outsources. The table maps what the MSP provides to its financial-entity clients' obligations (or, for an
internal platform team, to its own): the controls, and testing evidence the clients can rely on under DORA
Art. 25, 28 and 30. This is an engineering mapping for review, not a certification or legal opinion.

| Framework | Topic | Where it is addressed |
| --- | --- | --- |
| DORA Art. 6, 16 | ICT risk management framework (Art. 16: simplified) | Invariants, risk ledger and findings (RFC sections 2, 8, 9); graduation table (section 11) |
| DORA Art. 11 | ICT response and recovery | V-07 gateway rebuild, V-10 site failover, V-04 partition behaviour |
| DORA Art. 12 | Backup, restoration, recovery | Per-tenant backup namespaces with client-side keys in offline escrow; V-08, V-10 |
| DORA Art. 25 | Testing of ICT tools and systems | Scheduled drills with signed, hash-chained evidence (daily and weekly) |
| DORA Art. 28, 30 | ICT third-party risk, contract provisions | No third-party control plane; the remaining providers (Healthchecks.io, deSEC, Let's Encrypt) named for the clients' register |
| FINMA Circ. 2018/3 | Outsourcing | Sites in the same jurisdiction for C3/C4 data by default; evidence an auditor can verify independently |
| FINMA Circ. 2023/1 | Operational risks and resilience | Data classes with log scrubbing (V-03); detection canary (V-05); recovery drills (V-07, V-08, V-10) |
| ISO/IEC 27001:2022 A.8.20, A.8.22 | Network security, segregation | Two-layer tenant isolation (V-01/V-02); host management only from the operator over its own WireGuard plane, spoofed sources tested |
| A.8.13, A.5.30 | Backup, ICT readiness for continuity | V-08 restore, V-10 failover, V-07 rebuild |
| A.8.15, A.8.16 | Logging, monitoring | Hosts seal their journals (Forward Secure Sealing) with an off-host copy; alerting with paging health checks |
| A.8.24 | Cryptography | Offline root, name-constrained intermediates, 7-day leaves; WireGuard planes; encrypted backups |
| A.8.11 | Data masking | Allowlist for C3, regex redaction with a tested corpus (V-03) |
| A.8.9, A.8.32 | Configuration and change management | Everything from code; four-eyes promotion of package snapshots |

## Limits

- One host per site. Production runs a three-node cluster per site, never clustered across the WAN.
- The backup server is a VM on Site B's own hypervisor; production puts it on dedicated hardware and adds
  an off-domain immutable copy.
- One operator workstation holds the trust anchors: the offline root, the backup-key escrow, both four-eyes
  approver keys and the evidence signing key.
- The lab hosts keep the operator's pre-existing Tailscale, and `vmbr0` forwarding for a non-kit VM
  (isolated from guest networks); both are documented deviations outside the kit.
- The evidence comes from the operator's own drills; no third party has audited it.

## Decisions and trade-offs

Architecture is defined as much by what is excluded as by what is built. Rather than building a hyperscaler
stack for a mid-sized footprint, this design focuses on operational determinism, auditability, and a clean
migration path:

| Decision | Chosen approach | Rejected alternative | Rationale |
| :--- | :--- | :--- | :--- |
| **Hypervisor and edge substrate** | Proxmox VE and PBS; nftables edge gateways from code | Day-1 OpenStack | Avoids control-plane overhead where VM count, rather than multi-tenant self-service, is the primary driver. |
| **Cluster topology** | Shared-nothing sites with a local three-node cluster per site | Clusters or synchronous replication stretched across the WAN | Eliminates cross-site split-brain failure modes and WAN latency sensitivity; recovery relies on tested backup and restore drills with qualified RTOs. |
| **Network fabric** | Plain WireGuard site links, nftables gateways, and PVE VLAN SDN for tenant networks | A managed mesh VPN or an overlay fabric | Avoids third-party control planes and keeps packet paths, fail-closed forwarding rules, and spoofed-source verification transparent enough to audit line by line. |
| **Container orchestration** | Deferred (IaaS-first) | Bare-metal Kubernetes | Prevents mixing cluster-orchestration complexity with hypervisor fault domains; Kubernetes belongs on top of the IaaS layer once introduced. |
| **Control and evidence** | Automated drills and escrow keys | Manual runbooks and static documentation | DORA and FINMA accountability stays with the regulated entity; compliance posture is treated as continuously verifiable state across 35 test suites. |

### Graduation path to OpenStack and Kubernetes

This kit is designed as an immediate VMware replacement, not a dead end. As set out in the RFC's non-goals
([section 2](docs/rfc-001.md#2-invariants-non-goals-assumptions)), the trigger to introduce OpenStack is tenant
demand for self-service networking and isolated identity, not raw VM scale. When that threshold is reached,
Kubernetes deploys on top of OpenStack rather than bare metal; the OS-layer roles (host hardening, PKI,
telemetry agents, evidence drills) carry over intact, while the routing, isolation and provisioning layers are
replaced.

## Stack

- **Substrate:** Proxmox VE 9.3 and Proxmox Backup Server; AlmaLinux 10 guests
- **Provisioning:** OpenTofu (encrypted state, API tokens only) and Ansible (dynamic inventory from a
  typed OpenTofu contract)
- **Network and PKI:** plain in-kernel WireGuard, nftables, HAProxy; step-ca with an offline root and one
  name-constrained intermediate per site
- **Observability:** Grafana Alloy, Loki, Prometheus; self-hosted ntfy and Healthchecks.io dead-man checks

No third-party control plane.

## Repository map

| Path | Contents |
| --- | --- |
| `docs/rfc-001.md` | The design: invariants, network, components, drills, findings, graduation |
| `docs/tco-risk-comparison.md` | Five-year cost and risk: VCF, a conventional Proxmox stack, this kit |
| `tofu/` | OpenTofu: VMs, per-VM hypervisor firewalls, the topology contract for Ansible |
| `playbooks/` | Ansible: edge gateways, PKI, package mirror, observability, ingress |
| `config/` | Dynamic inventory; PII redaction patterns and their test corpus |
| `lab/bootstrap-pve-host.sh` | Host-admin stages (run as root on a PVE host via `lab/push-stage.sh`) |
| `lab/verify/` | The drills; each writes evidence JSON |
| `lab/evidence/` | The scheduled evidence runner |
| `lab/workstation/` | Operator-side tooling: keys into the Keychain, certificates, failover |

## Conventions

- No real hostnames, public addresses, storage names or secrets in Git: they live in the gitignored
  `.env` (template: `.env.example`). CI runs gitleaks on every push.
- Keys are generated where they are used; private keys never leave their host and never enter
  OpenTofu state. Secrets reach scripts through the Keychain or stdin, never argv.
- A control counts only when an active check proves it (`systemctl is-active` and `changed=0` are not
  proof). Workstation scripts run on stock macOS (bash 3.2).

Getting started on a lab: [`lab/README.md`](lab/README.md) brings up Plane 1; the RFC lists the
stages in order.

## How this was built

The architecture, decisions, regulatory mapping, and acceptance criteria are mine; an AI coding assistant
wrote most of the code and drafted much of the documentation under my direction and review. Every drill ran
against live infrastructure, and the 73 findings record where it broke the design or the drills themselves.

## License

[Apache License 2.0](LICENSE).
