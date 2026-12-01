# TCO and risk: VCF vs. a conventional Proxmox stack vs. this kit

| | |
| --- | --- |
| Status | Draft, 2026-12-01. Prices retrieved 2026-12-01; labour figures are stated estimates unless marked as measured. Main tables in EUR at an EU labour rate; Swiss figures in CHF below |
| Backs | The commercial claim in [RFC-001](rfc-001.md)'s opening paragraph: the kit is compared against a conventional manual 3-node PVE + PBS + OPNsense/VyOS + Grafana stack, not just VCF |
| Scope | Five-year cost of the software and of the testing labour that differs between the options, for two production sizes; the risks the money does not show |

## Bottom line

- **Licensing separates VCF from both Proxmox options.** Over five years VCF costs 1.7 to 4.4 times as much as
  either Proxmox option at the small size, and 2.6 to 6.4 times as much at the large one. Per-core
  subscriptions, plus a backup product that PBS cannot replace on ESXi, make up most of the difference.
- **Licensing barely separates the kit from a conventional Proxmox stack.** Both pay the same Proxmox
  subscriptions. The kit is cheaper only through testing labour: one adoption effort, then drill upkeep in
  place of manual control tests. In this model it comes out 26 % (small) and 25 % (large) cheaper over five
  years, and it loses that lead if upkeep approaches the manual effort (break-even below). At Swiss
  labour rates the lead grows to 28 % (S) and 27 % (L), CHF 65,100 and CHF 152,200 over five years.
- **Assurance separates the kit from a conventional Proxmox stack.** Measured in the lab, 686 checks run
  unattended every day in 34 minutes, each run signed and archived. A manual programme tests quarterly.
  Control drift is found within a day instead of within a quarter, and the evidence is the same artefact the
  auditor reads.

## Options

| | A: VMware Cloud Foundation | B: Conventional Proxmox | C: This kit |
| --- | --- | --- | --- |
| Hypervisor, storage | vSphere, vSAN (in VCF) | Proxmox VE (Ceph or local storage, no licence) | Same as B |
| Network isolation, edge | NSX (in VCF) | OPNsense or VyOS, configured by hand | nftables on AlmaLinux edge gateways, from code, fail-closed (RFC section 3) |
| Backup | Third-party product (Veeam assumed) | Proxmox Backup Server | PBS with per-tenant keys in escrow |
| Monitoring | Aria Operations (in VCF) | Grafana stack, configured by hand | Grafana Alloy, Loki, Prometheus, from code, with paging health checks |
| Control testing | Manual programme | Manual programme | Scheduled drills writing signed evidence (DORA Art. 25) |

All three run the same production shape from RFC section 11: three nodes per site, two shared-nothing sites,
backups on dedicated hardware.

## Reference deployments

| Size | VMs, tenants | Nodes | Sockets | Cores | PBS servers |
| --- | --- | --- | --- | --- | --- |
| S | 50 VMs, 2 tenants | 2 sites x 3 nodes, 2 x 16-core CPUs each | 12 | 192 | 2 |
| L | 500 VMs, 20 tenants | 2 sites x 5 nodes, 2 x 32-core CPUs each | 20 | 640 | 2 |

Hardware is left out: the same servers run all three options. VCF's hardware compatibility list and vSAN
ReadyNode requirements can make A's hardware dearer, which this model does not count in A's disfavour.

## Prices used

| Item | Price per year | Basis |
| --- | --- | --- |
| VCF, per core | €360 central; €185 low, €485 high | No official list. €362 from one EU reseller (Sep 2026); $185-275 negotiated, $350 widely cited list, $485 high list (sources 1-4). 16-core minimum per CPU; order minimum 72 or 96 cores reported (both sizes exceed it). USD taken at par |
| Veeam Data Platform Foundation, per VM | €140 | About $147 per instance at reseller prices, sold in 10-packs (source 5) |
| Proxmox VE Standard, per socket | €550 | Official page: 10 tickets/year, 4-hour response, 24/7 from end of 2026 (source 6) |
| Proxmox Backup Server Standard, per server | €2,240 | Official page: 15 tickets/year, 4-hour response (source 7) |
| OPNsense Business Edition, per firewall | €149 | Official shop; support sold separately and not counted (source 8). Two HA pairs |
| Kit-only services | €0 | Healthchecks.io free tier, deSEC, Let's Encrypt; ntfy self-hosted |

Standard is the lowest Proxmox tier with a 4-hour response, the floor for a regulated MSP. Premium (€1,100
per socket, €4,480 per PBS server) adds €11,080 (S) or €15,480 (L) per year to options B and C.

## Labour that differs between the options

Base operations (patching, capacity, tickets) are assumed equal across the options and left out. Only the
labour that the options change is counted, at a loaded €95 per hour (about €140,000 per year over 1,480
productive hours), an EU rate; the Swiss figures below use CHF 130 per hour.

| Item | S | L | Applies to | Basis |
| --- | --- | --- | --- | --- |
| Manual control testing and evidence, per year | 244 h | 460 h | A, B | Estimate: a quarterly cycle (40 h S, 80 h L) covering what V-01 to V-10 and Tests 1-3 cover, an annual DR test (24 h, 40 h), and collating evidence for one audit (60 h, 100 h) |
| Drill upkeep, per year | 100 h | 150 h | C | Estimate: about 2-3 h a week. Upkeep is real: the lab found and fixed seven defects in its own drills during the build (RFC F-67 to F-73) |
| Kit adoption, once | 240 h | 400 h | C | Estimate: adapting inventories, tenants and drills to one MSP; more tenants mean more per-tenant facts (RFC section 11, seam 2) |
| Migration off VMware, once | 150 h | 1,500 h | B, C | Estimate: 3 h per VM; A is the status quo and pays none |

Measured in the lab, for scale: the daily run covers 20 suites and 686 checks in 34 minutes with nobody
present (2026-12-01); a gateway rebuild after assumed compromise takes 16.5 minutes of active work (V-07); a
cross-site restore of a thin 10 GiB disk takes 37 s (V-08).

## Five-year cost

Software subscriptions for five years plus the labour above; hardware and base operations excluded.

| Size | A: VCF (central) | A: low / high | B: Conventional Proxmox | C: This kit |
| --- | --- | --- | --- | --- |
| S, per year (software) | €76,120 | €42,520 / €100,120 | €11,676 | €11,080 |
| S, five years | **€496,500** | €328,500 / €616,500 | **€188,530** | **€139,950** |
| L, per year (software) | €300,400 | €188,400 / €380,400 | €16,076 | €15,480 |
| L, five years | **€1,720,500** | €1,160,500 / €2,120,500 | **€441,380** | **€329,150** |

How the five-year figures break down:

| | S: A | S: B | S: C | L: A | L: B | L: C |
| --- | --- | --- | --- | --- | --- | --- |
| Software | €380,600 | €58,380 | €55,400 | €1,502,000 | €80,380 | €77,400 |
| Testing labour (or upkeep) | €115,900 | €115,900 | €47,500 | €218,500 | €218,500 | €71,250 |
| Migration, once | | €14,250 | €14,250 | | €142,500 | €142,500 |
| Kit adoption, once | | | €22,800 | | | €38,000 |

**Break-even between B and C.** C saves the difference between manual testing and drill upkeep each year,
and pays the adoption once. At S it stays ahead while upkeep stays under about 196 hours a year (manual 244 h
minus adoption spread over five years); at L, under about 380 hours. If upkeep matched the manual effort, C
would cost roughly the adoption effort more than B (€22,800 S, €38,000 L, less the firewall subscriptions it avoids) and keep only its advantage in coverage.

**What moves the result.** The VCF per-core price moves A by -€168,000 to +€120,000 (S) and -€560,000 to
+€400,000 (L) over five years and never brings it near B or C. Moving both Proxmox options to Premium adds
€55,400 (S) or €77,400 (L) to each over five years. The B-C gap depends almost entirely on the two labour
estimates, which a pilot should replace with measured hours.

### Swiss figures (CHF)

The same model for a Swiss operator: EUR prices converted at 1 CHF = 1.10 EUR (the rate of recent months),
labour at a loaded CHF 130 per hour (a senior infrastructure engineer at CHF 145,000-185,000 gross, plus
employer contributions and overhead, over about 1,700 productive hours). The hours are unchanged.

| Size | A: VCF (central) | A: low / high | B: Conventional Proxmox | C: This kit | C cheaper than B by |
| --- | --- | --- | --- | --- | --- |
| S, five years | CHF 504,600 | CHF 351,900 / CHF 613,700 | CHF 231,200 | CHF 166,100 | CHF 65,100 (28 %) |
| L, five years | CHF 1,664,500 | CHF 1,155,400 / CHF 2,028,100 | CHF 567,100 | CHF 414,900 | CHF 152,200 (27 %) |

Swiss labour makes testing hours dearer and EUR subscriptions cheaper, so the kit's lead over a
conventional stack widens; the break-even hours stay the same, because both sides scale with the rate. VCF
still costs 1.5 to 3.7 times as much as either Proxmox option (S) and 2.0 to 4.9 times (L): the dearer
migration narrows the gap at L, the licences still dominate.

## Risks the money does not show

| Risk | A: VCF | B: Conventional Proxmox | C: This kit |
| --- | --- | --- | --- |
| Price changes by the vendor | High: per-core repricing since 2024; order minimums of 72, then 96 cores reported; one source reports VVF doubling in Nov 2026 (sources 2, 4) | Low: published per-socket prices | Low: as B |
| Exit cost | High: VM format, NSX and vSAN tie workloads to the platform | Low: open formats; a manual configuration has to be rediscovered | Low: open formats, and the whole configuration is in Git |
| Concentration (DORA Art. 28, 29) | One vendor for hypervisor, network, storage and monitoring | Several vendors, each replaceable | As B, minus the firewall vendor |
| Control drift found | At the next manual test (up to a quarter) | As A | Within a day: drills run daily and a failed or missed run pages |
| Audit evidence | Screenshots and tickets assembled per audit | As A | Signed, hash-chained runs on an off-host sink; an auditor can re-verify them |
| Rebuild after compromise | Vendor tooling; manual NSX and edge work | Manual rebuild from configuration backups | Measured: 16.5 min active for an edge gateway (V-07) |
| Skills | Widely available VMware skills | Proxmox skills, growing | Proxmox plus code skills (OpenTofu, Ansible, shell); key-person risk until the drills are shared by a team (RFC ASM-06) |
| Feature depth | Mature: DRS, NSX micro-segmentation, a certified ecosystem | Fewer integrated features; per-VM firewall and HA in the box | As B; isolation proven in two independent layers (V-01/V-02) |
| Vendor accountability | One support contract for the stack | Proxmox support for PVE and PBS; the rest is the MSP's | As B; the edge, PKI and observability are the MSP's own code |

## What this model leaves out

- Hardware, power, rack space and WAN, assumed equal; VCF's hardware requirements may raise A.
- Base operations labour, assumed equal; VCF's integrated tooling may lower it, and a hand-run stack may
  raise it.
- Discounts beyond those sources report, multi-year terms and currency movements.
- Training, and the cost of a migration failing.
- The labour hours are estimates for a pilot to replace; the lab measured how long drills take, not how long a
  manual programme takes.

## Sources

1. Redress Compliance, VCF pricing in 2026: https://redresscompliance.com/vmware-vcf-pricing-2026
2. AceMQ, VCF 9 licensing (cores, minimums, quotes): https://acemq.com/guides/vcf-9-licensing/
3. Atonement Licensing, VCF pricing 2026: https://atonementlicensing.com/blog/vmware-cloud-foundation-pricing-2026/
4. C4C Group, VMware pricing 2026 and the November 2026 price rises: https://www.c4cgroup.co.uk/guides/vmware-renewal-calculator/ and https://www.c4cgroup.co.uk/vmware-price-rises-november-2026/
5. SHI, Veeam Data Platform Foundation Universal License: https://www.shi.com/product/46222321/Veeam-Data-Platform-Foundation-Universal-License
6. Proxmox VE subscriptions (official): https://proxmox.com/en/products/proxmox-virtual-environment/pricing
7. Proxmox Backup Server subscriptions (official): https://proxmox.com/en/products/proxmox-backup-server/pricing
8. OPNsense Business Edition (official shop): https://shop.opnsense.com/product/opnsense-business-edition/

Sources 1-5 are resellers and advisers, not Broadcom or Veeam; Broadcom publishes no VCF price list. Confirm
current prices with a quote before relying on them.
