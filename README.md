# private-cloud-reference

[![ci](https://github.com/lcmaerz/private-cloud-reference/actions/workflows/ci.yml/badge.svg)](https://github.com/lcmaerz/private-cloud-reference/actions/workflows/ci.yml)

A reference architecture for a small regulated European MSP (50-500 VMs, 2-20 tenants) leaving VMware:
two shared-nothing Proxmox VE sites, built entirely from code, where every control has an executable
drill that writes timestamped, signed evidence. Lab substrate, production patterns: one host per site
here, three-node clusters in production.

The design is [RFC-001](docs/rfc-001.md). What the lab does not prove, and what each lab constraint
becomes in production, is in [RFC-001 section 11](docs/rfc-001.md#11-lab-scope-and-production-graduation).

## Stack

Proxmox VE 9.3 + Proxmox Backup Server · AlmaLinux 10 guests · OpenTofu (encrypted state, API tokens only)
+ Ansible (dynamic inventory from a typed OpenTofu contract) · plain in-kernel WireGuard · nftables ·
step-ca (offline root, one name-constrained intermediate per site) · Grafana Alloy, Loki, Prometheus ·
HAProxy · self-hosted ntfy + Healthchecks.io dead-man checks. No third-party control plane.

## Verified results

Every number below comes from a drill run against the lab; the drills live in `lab/verify/`.

| Drill | Control | Result |
| --- | --- | --- |
| V-01/V-02 | Tenant egress and cross-tenant isolation, two layers tested separately | Isolation and fail-closed drills pass: hypervisor layer stops the tenant before the gateway (zero frames), gateway layer counts every drop |
| V-03 | PII scrubbing and write-only log access | C3 keeps 5 allowlisted fields; 11 RE2 patterns, 134-check corpus with negatives and mutants |
| V-04 | WAN partition between the sites | Dead-man reports the partition after 46-50 s (target < 90 s); the buffered backlog is delivered after healing |
| V-05 | Detection pipeline canary | auditd and yara canaries page in 5-20 s (target < 60 s) |
| V-06 | State and package hygiene | OpenTofu state and plans are ciphertext; tenants patch only from a signed, four-eyes-promoted mirror |
| V-07 | Edge gateway rebuild after assumed compromise | 16.5 min active: certificates revoked, new keys, every peer re-keyed; isolation, ingress and metrics drills pass again |
| V-08 | Cross-site restore with escrowed keys | RTO 37 s for a 10 GiB disk; integrity checked before boot; the wrong key is refused |
| V-09 | Public ingress, TLS passthrough for C3 | 41 checks from the internet: the tenant's key exists only on the tenant VM |
| V-10 | Operator-triggered DNS failover to Site B | Both tenants restored and serving through Site B in 108 s |

The lab findings ([RFC section 9](docs/rfc-001.md#9-lab-findings-and-resolutions)) record every place where the lab disproved the design, and what
changed. 20 suites run daily and 15 weekly from a scheduler; each run is signed and appended to a
hash-chained manifest on the off-host audit sink (altering an earlier entry breaks every later one), and a
missed run pages.

## Topology

```mermaid
flowchart TB
  OP["Operator workstation<br/>keys in Keychain"]
  NET(("Internet"))
  subgraph A["Site A · pve-site-a"]
    EA["edge-gw-a<br/>nftables · forward gate"]
    PA["Platform 101<br/>ca-a · mirror · telemetry gateway"]
    DA["DMZ 102<br/>SNI proxy"]
    TA["Tenant A 110 · C3"]
    TB["Tenant B 120 · C2"]
  end
  subgraph B["Site B · pve-site-b"]
    EB["edge-gw-b"]
    PB["Platform 201<br/>ca-b · Loki · Prometheus"]
    DB["DMZ 202<br/>DR proxy"]
    DR["DR 210 / 220<br/>restored on failover"]
    HP["Host plane vmbr91<br/>PBS · audit sink"]
  end
  subgraph T["Third location"]
    NT["ntfy · dead-man"]
  end
  OP -. "Plane 1 · wg-oob · hosts only" .-> A
  OP -. "Plane 1 · wg-oob" .-> B
  OP -- "Plane 2 · wg0" --> EA
  OP -- "Plane 2 · wg0" --> EB
  EA <-- "Plane 3 · wg0 · per-flow /32" --> EB
  NET -- "443" --> EA --> DA --> TA
  DA --> TB
  NET -- "443 (DR)" --> EB --> DB --> DR
  EA --- PA
  EB --- PB
  A -. "backups · host journals" .-> HP
  PB -- "pages · dead-man" --> NT
  PA -. "dead-man" .-> NT
```

Planes: hypervisor management (`wg-oob`, operator only), guest administration and inter-site traffic
(`wg0` on the edge gateways), and the Site B host plane (`vmbr91`: backups and the off-host audit copy).
Tenants have no SSH, hypervisor or VPN access; the operating model is fully managed.

## Regulatory alignment

How the controls map to the frameworks the design targets. This is an engineering mapping for review,
not a certification or legal opinion.

| Framework | Topic | Where it is addressed |
| --- | --- | --- |
| DORA Art. 11 | ICT response and recovery | V-07 gateway rebuild, V-10 site failover, V-04 partition behaviour |
| DORA Art. 12 | Backup, restoration, recovery | Per-tenant PBS namespaces with client-side keys in offline escrow; V-08, V-10 |
| DORA Art. 6, 16 | ICT risk management framework (Art. 16: simplified) | Invariants, risk ledger and findings (RFC sections 2, 8, 9); graduation table (section 11) |
| DORA Art. 25 | Testing of ICT tools and systems | Scheduled drills with signed, hash-chained evidence (daily and weekly) |
| DORA Art. 28, 30 | ICT third-party risk, contract provisions | No third-party control plane (INV-04); register entries for Healthchecks.io, deSEC, Let's Encrypt |
| FINMA Circ. 2018/3 | Outsourcing | Same-jurisdiction sites for C3/C4 data (ASM-07); evidence an auditor can verify independently |
| FINMA Circ. 2023/1 | Operational risks and resilience | Data classes C2/C3 with scrubbing (V-03); detection canary (V-05); recovery drills (V-07, V-08, V-10) |
| ISO/IEC 27001:2022 A.8.20, A.8.22 | Network security, segregation | Two-layer tenant isolation (V-01/V-02); host management only from the operator over `wg-oob` (Test 3) |
| A.8.13, A.5.30 | Backup, ICT readiness for continuity | V-08 restore, V-10 failover, V-07 rebuild |
| A.8.15, A.8.16 | Logging, monitoring | Hosts seal their journals (FSS) with an off-host copy; alerting with paging health checks |
| A.8.24 | Cryptography | Offline root, name-constrained intermediates, 7-day leaves; WireGuard planes; encrypted backups |
| A.8.11 | Data masking | Allowlist for C3, regex redaction with a tested corpus (V-03) |
| A.8.9, A.8.32 | Configuration and change management | Everything from code; four-eyes promotion of package snapshots |

## Repository map

| Path | Contents |
| --- | --- |
| `docs/rfc-001.md` | The design: invariants, network, components, drills, findings, graduation |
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

## License

[Apache License 2.0](LICENSE).
