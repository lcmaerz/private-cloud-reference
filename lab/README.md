# Lab bootstrap: Plane 1 (`wg-oob`)

Goal: reach each PVE host's API (`:8006`) and SSH over plain WireGuard on `10.90.253.0/24`,
UDP port `SITE_*_WG_OOB_PORT` (default `51821`), while Tailscale stays in place as the fallback.

| Address | Peer |
| --- | --- |
| `10.90.253.1` | `pve-site-a` |
| `10.90.253.2` | `pve-site-b` |
| `10.90.253.10` | operator workstation |

## Steps

1. **Workstation key.** In the WireGuard app, *Add Empty Tunnel* named `wg-oob`. Put its
   public key into `OPERATOR_WG_PUBKEY` in `.env` (copy `.env.example` first).
2. **Host stage.** From the repo root, over the existing SSH path:
   ```
   lab/push-stage.sh site-a wg-oob
   ```
   It prints the host's public key. Repeat with `site-b` when ready.
3. **Port forward.** For a host behind a router, forward the wg-oob port to it
   (`lab/router/mikrotik-wg-oob.rsc.example`). A host with its own public IP needs nothing,
   unless the provider runs a firewall in front of it.
4. **Workstation peer.** Run `lab/workstation/render-wg-oob.sh`: it reads the endpoints from
   `.env`, fetches each host key over SSH and writes `lab/workstation/wg-oob.conf` (gitignored).
   In the WireGuard app, edit the `wg-oob` tunnel, keep its `PrivateKey` line, replace the
   rest with that file, then activate it.
5. **Check.**
   ```
   lab/verify/wg-oob-check.sh site-a
   ```
   Passes only when the API and SSH answer on the tunnel address. It writes a local evidence file under `evidence/` (gitignored).
   The SSH half uses plain `sshd` with key auth (`BatchMode`), not Tailscale SSH: the
   workstation's SSH public key must be in the login user's `authorized_keys` on the host
   (for root on PVE: `/etc/pve/priv/authorized_keys`). Tailscale SSH works without one, so
   check this before blaming the tunnel.

## Host firewall (`firewall` stage)

```
lab/push-stage.sh site-a firewall          # applies, arms a 600 s rollback
lab/verify/wg-oob-check.sh site-a          # plus: Tailscale path, public ports closed
lab/push-stage.sh site-a firewall-confirm  # keep it
```
Without `firewall-confirm` the backup in `/root/cloud-ref/firewall/backup-<ts>/` is restored
automatically. Check any guests with their own public IPs before and after.

Tailscale is removed or blocked only after this check passes (its own card). To use another port (the stage refuses one already in use), set `SITE_A_WG_OOB_PORT` /
`SITE_B_WG_OOB_PORT` in `.env` and re-run the stage; then move the router forward, any
`host.fw` rule and the workstation endpoint to the new port.

The Proxmox
firewall split is also its own card; if the firewall is already enabled, the host stage
prints the three rules the tunnel needs in the meantime.

Rollback on a host: `systemctl disable --now wg-quick@wg-oob`.

## API tokens (`tokens` stage, INV-02)

```
lab/push-stage.sh site-a tokens            # policy, pools, roles, users, tokens, ACLs
lab/workstation/fetch-tokens.sh site-a     # secrets -> login Keychain, host copy deleted
lab/verify/tokens-check.sh site-a          # boundary + policy, writes evidence
```
Set `SITE_A_VM_STORAGE` in `.env` first. Re-running is safe: existing tokens are kept
(their secret can't be shown again); rotation is its own card.

## Guest networks (`sdn` stage)

```
lab/push-stage.sh site-a sdn      # vmbr90, zone cloudref, VNets, VNet ACLs (after tokens)
lab/verify/sdn-check.sh site-a
```
It reloads host networking once to add `vmbr90`, but refuses if the GUI has pending network
changes or the running config differs from the file, and puts the file back if host
addresses or routes move.

## Template (`template` stage, ASM-01)

```
lab/push-stage.sh site-a template     # signed + checksummed AlmaLinux 10 image -> tmpl-almalinux-10
lab/verify/template-check.sh site-a
```
Downloads about 530 MB on the host. To rebuild from a newer image: `qm destroy <vmid>` on the
host, then re-run (optionally with `TEMPLATE_IMAGE=<dated file name>`).

## OpenTofu (`tofu/`)

```
brew install opentofu
tofu/run.sh init-passphrase          # once: state passphrase -> Keychain (keep an offline copy)
tofu/run.sh init
tofu/run.sh plan -out=spike.tfplan
tofu/run.sh apply spike.tfplan
lab/verify/tofu-state-check.sh spike.tfplan
```
Needs `SITE_A_NODE` and `SITE_A_VM_STORAGE` in `.env` and the Site A tokens in the Keychain
(`lab/workstation/fetch-tokens.sh site-a`).

## Ansible inventory

```
ansible-inventory -i config/inventory/tofu_inventory.py --graph
```
Built from the `topology_contract` OpenTofu output (no static hosts file). Edge gateways are
reached on `wg0`; everything else jumps through its site's edge gateway.

## Edge gateway Day-0 (`edge-bootstrap`)

```
tofu/run.sh apply -var power_on=true -var edge_day0_ssh=true   # temporary SSH from OPERATOR_PUBLIC_IP
lab/edge-day0.sh site-a                                         # bootstrap-edge.yml over that path
lab/workstation/render-wg-oob.sh                                # adds the edge-gw-a wg0 peer; paste into the app
lab/edge-day0.sh site-a --close                                 # over wg0: drop the Day-0 rule on the gateway
tofu/run.sh apply -var power_on=true                            # drop it on the hypervisor firewall
lab/verify/edge-day0-check.sh site-a
```
Needs `SITE_A_EDGE_WAN_ADDR`, `SITE_A_EDGE_WAN_GW` and `OPERATOR_PUBLIC_IP` in `.env`, and the
VM key loaded (`ssh-add --apple-use-keychain ~/.ssh/cloud-ref_ed25519`).

## Edge gateway ruleset (`edge-nft`)

```
ansible-playbook playbooks/edge-gw.yml -l edge-gw-a     # over wg0
lab/verify/edge-nft-check.sh site-a
```
Loads the full `msp-edge` ruleset with a 3-minute rollback that only a fresh SSH connection
cancels. VLANs per site live in `playbooks/vars/site-<x>.yml`.

## Test 1: negative permission checks

```
lab/verify/tokens-check.sh site-a     # pools, token policy, host network listing
lab/verify/test-1.sh site-a           # VM-level write matrix + probe start/stop drill
```
Write probes never change a VM: they carry a wrong digest, so a permitted write fails with
"checksum mismatch" and a forbidden one with 403. The probe drill really starts and stops
`probe-a-110`.

## Test 2: layered isolation and fail-closed gateway

```
lab/verify/test-2.sh site-a isolation      # non-destructive; starts/stops the probe
lab/verify/test-2.sh site-a fail-closed    # breaks and restores edge-gw-a's firewall, reboots it
```
`fail-closed` arms a 10-minute timer on edge-gw-a that restores the ruleset if a case hangs.
After recreating `probe-a-110`, re-run `lab/push-stage.sh site-a tokens` (PVE drops the probe
token's VM ACL with the VM) and `ssh-keygen -R 10.90.110.250`.

## Test 3: host firewall coexistence

```
lab/verify/test-3.sh site-a
lab/verify/test-3.sh site-b
```
Creates and removes a temporary network namespace on the host (spoof test) and loads and
removes a temporary `msp_oob` table; restarts `proxmox-firewall` once.
