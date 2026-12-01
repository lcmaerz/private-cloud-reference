# Sprint 1 spike, Site A (RFC-001 section 8): edge-gw-a, tenant-a-app-01, probe-a-110.
#
# First boot is two-phase and fail-closed (E-02): with power_on = false (default) every VM
# is created stopped and the tenant VM's hypervisor firewall is applied; a second apply
# with power_on = true starts edge-gw-a and tenant-a-app-01. `tofu/run.sh up` does both.
# probe-a-110 is never started by OpenTofu; drills power it with the probe token.

locals {
  site_a_template_vmid = 8190
  site_a_vmid_range    = [8100, 8199]
  site_a_vmids = {
    edge_gw_a       = 8101
    dmz_proxy_a     = 8102
    alloy_gw_a      = 8110
    ca_a            = 8112
    repo_serve_a    = 8111
    repo_sync_a     = 8113
    tenant_a_app_01 = 8121
    tenant_b_app_01 = 8122
    probe_a_110     = 8150
  }

  # bpg/proxmox 0.124 takes network_device as a list of complete objects.
  nic = {
    bridge       = null
    disconnected = false
    enabled      = null # deprecated in 0.124; omitting the NIC is how to disable it
    firewall     = false
    mac_address  = null
    model        = "virtio"
    mtu          = null
    queues       = null
    rate_limit   = null
    trunks       = null
    vlan_id      = null
  }

  # Startup tiers (section 6, F-23): each VM carries a tier-<name> tag; the host-admin
  # `startup` stage (lab/bootstrap-pve-host.sh) turns it into PVE's startup order/up/down.
  # Setting `startup` needs Sys.Modify on / (it orders the whole node's boot), which the
  # OpenTofu tokens never get (INV-02), so OpenTofu sets only on_boot and the tag and
  # ignores `startup`. The tier table lives in the stage.

  # IPAM: third octet = VLAN ID (section 5).
  tenant_a = {
    vlan    = 110
    vnet    = "vnetta"
    gateway = "10.90.110.1"
  }
}

# VMID ranges per site are part of the design (section 6); refuse a plan that leaves them.
resource "terraform_data" "site_a_vmid_range" {
  input = local.site_a_vmids
  lifecycle {
    precondition {
      condition     = alltrue([for id in values(local.site_a_vmids) : id >= local.site_a_vmid_range[0] && id <= local.site_a_vmid_range[1]])
      error_message = "Site A VMIDs must be in 8100-8199."
    }
  }
}

variable "power_on" {
  description = "Start edge-gw-a and tenant-a-app-01. Only after an apply with power_on = false has created their firewalls."
  type        = bool
  default     = false
}

variable "vm_ssh_public_key" {
  description = "SSH public key cloud-init installs for the ops user (run.sh reads VM_SSH_PUBKEY_FILE)."
  type        = string

  validation {
    condition     = can(regex("^ssh-ed25519 [A-Za-z0-9+/=]+( .*)?$", trimspace(var.vm_ssh_public_key)))
    error_message = "vm_ssh_public_key must be one ssh-ed25519 public key."
  }
}

# --- edge-gw-a (platform token) -------------------------------------------------------
resource "proxmox_virtual_environment_vm" "edge_gw_a" {
  provider    = proxmox.site_a_platform
  node_name   = var.site_a_node
  vm_id       = local.site_a_vmids.edge_gw_a
  name        = "edge-gw-a"
  description = "cloud-ref spike: Site A edge gateway (nftables, wg0, DNS, NTP)."
  tags        = ["cloud-ref", "spike", "platform", "tier-edge"]
  pool_id     = "cloud-ref-platform"

  started         = var.power_on
  on_boot         = true
  stop_on_destroy = true

  lifecycle {
    # Set by the host-admin `startup` stage from the tier tag (F-23).
    ignore_changes = [startup]
  }

  clone {
    vm_id        = local.site_a_template_vmid
    full         = true
    datastore_id = var.site_a_vm_storage
  }

  cpu {
    type  = "x86-64-v3"
    cores = 2
  }
  memory {
    dedicated = 1024
  }
  operating_system {
    type = "l26"
  }
  serial_device {}
  vga {
    type = "serial0"
  }
  agent {
    enabled = true
    timeout = "5m"
    # No addresses until the Day-0 path configures it (edge-bootstrap): don't wait for one.
    wait_for_ip {
      disabled = true
    }
  }

  network_device = [
    # eth0: WAN on vmbr0 with its own bridged public IPv4. The hypervisor firewall below
    # pins the address (ipfilter) and admits only wg0 and the temporary Day-0 SSH.
    # The MAC is pinned (V-07): a rebuilt gateway keeps it, in case the hoster binds the
    # extra IPv4 to it. A pinned MAC no longer triggers the firewall's replacement, so a rebuild
    # must also replace module.edge_gw_a_wan_firewall.terraform_data.instance (v07-check.sh does;
    # PVE deletes <vmid>.fw with the VM, E-02).
    merge(local.nic, { bridge = "vmbr0", firewall = true, mac_address = var.site_a_edge_wan_mac }),
    # eth1: trunk on vmbr90 for the Site A VLANs; nftables on the gateway is the filter.
    merge(local.nic, { bridge = "vmbr90", trunks = "101;102;110;120" }),
  ]

  initialization {
    datastore_id = var.site_a_vm_storage
    interface    = "ide2"
    # eth0 only; the trunk's VLAN subinterfaces are configured by Ansible.
    ip_config {
      ipv4 {
        address = var.site_a_edge_wan_address
        gateway = var.site_a_edge_wan_gateway
      }
    }
    dns {
      # Explicit, or PVE copies the host's search domain (the operator's tailnet) into guests.
      domain = "msp.internal"
      # Upstream for the gateway's own updates (Quad9, Swiss non-profit). Tenants never
      # see these: they resolve against edge-gw-a, which is non-recursive for them.
      servers = ["9.9.9.9", "149.112.112.112"]
    }
    user_account {
      username = "ops"
      keys     = [trimspace(var.vm_ssh_public_key)]
    }
  }
}

# Hypervisor firewall on edge-gw-a's WAN NIC: the gateway filters everything else itself,
# so this layer only pins its public address and keeps management off the internet.
module "edge_gw_a_wan_firewall" {
  source    = "./modules/vm-firewall"
  providers = { proxmox = proxmox.site_a_platform }

  node_name     = var.site_a_node
  vm_id         = proxmox_virtual_environment_vm.edge_gw_a.vm_id
  instance      = proxmox_virtual_environment_vm.edge_gw_a.network_device[0].mac_address
  addresses     = [split("/", var.site_a_edge_wan_address)[0]]
  output_policy = "ACCEPT"
  rules = concat(
    [{ type = "in", proto = "udp", dport = tostring(var.site_a_wg0_port), comment = "wg0 (Plane 2)" }],
    var.edge_day0_ssh ? [{ type = "in", proto = "tcp", dport = "22", source = var.operator_public_ip, comment = "TEMPORARY Day-0 SSH from the operator (edge_day0_ssh)" }] : [],
    # Public ingress (dmz-ingress): edge-gw-a DNATs tcp/443 to dmz-proxy-a. Closed unless
    # SITE_A_INGRESS_OPEN=1 in .env: this layer alone keeps the internet off the DMZ.
    var.site_a_ingress_open ? [{ type = "in", proto = "tcp", dport = "443", comment = "public HTTPS ingress -> dmz-proxy-a (site_a_ingress_open)" }] : [],
  )
}

# --- tenant-a-app-01 (tenant token) ---------------------------------------------------
resource "proxmox_virtual_environment_vm" "tenant_a_app_01" {
  provider    = proxmox.site_a_tenant
  node_name   = var.site_a_node
  vm_id       = local.site_a_vmids.tenant_a_app_01
  name        = "tenant-a-app-01"
  description = "cloud-ref spike: tenant A (C3) workload."
  tags        = ["cloud-ref", "spike", "tenant-a", "c3", "tier-tenant"]
  pool_id     = "cloud-ref"

  started         = var.power_on
  on_boot         = true
  stop_on_destroy = true

  lifecycle {
    # Set by the host-admin `startup` stage from the tier tag (F-23).
    ignore_changes = [startup]
  }

  clone {
    vm_id        = local.site_a_template_vmid
    full         = true
    datastore_id = var.site_a_vm_storage
  }

  cpu {
    type  = "x86-64-v3"
    cores = 2
  }
  memory {
    dedicated = 2048
  }
  operating_system {
    type = "l26"
  }
  serial_device {}
  vga {
    type = "serial0"
  }
  agent {
    enabled = true
    timeout = "5m"
  }

  network_device = [
    merge(local.nic, { bridge = local.tenant_a.vnet, firewall = true }),
  ]

  initialization {
    datastore_id = var.site_a_vm_storage
    interface    = "ide2"
    # PVE defaults to a dnf upgrade on first boot; tenants have no egress (INV-05), so it
    # can only fail and leave cloud-init in "error". Patching goes through repo-serve-a.
    upgrade = false
    ip_config {
      ipv4 {
        address = "10.90.110.21/24"
        gateway = local.tenant_a.gateway
      }
    }
    dns {
      # Explicit, or PVE copies the host's search domain (the operator's tailnet) into guests.
      domain  = "msp.internal"
      servers = [local.tenant_a.gateway]
    }
    user_account {
      username = "ops"
      keys     = [trimspace(var.vm_ssh_public_key)]
    }
  }
}

module "tenant_a_app_01_firewall" {
  source    = "./modules/vm-firewall"
  providers = { proxmox = proxmox.site_a_tenant }

  node_name = var.site_a_node
  vm_id     = proxmox_virtual_environment_vm.tenant_a_app_01.vm_id
  instance  = proxmox_virtual_environment_vm.tenant_a_app_01.network_device[0].mac_address
  addresses = ["10.90.110.21"]
  rules = [
    { type = "in", proto = "tcp", dport = "22", source = local.tenant_a.gateway, comment = "SSH via edge-gw-a (Ansible ProxyJump)" },
    { type = "out", proto = "udp", dport = "53", dest = local.tenant_a.gateway, comment = "DNS on edge-gw-a" },
    { type = "out", proto = "tcp", dport = "53", dest = local.tenant_a.gateway, comment = "DNS on edge-gw-a" },
    { type = "out", proto = "udp", dport = "123", dest = local.tenant_a.gateway, comment = "NTP on edge-gw-a" },
    { type = "out", proto = "tcp", dport = "80", dest = "10.90.101.11", comment = "package mirror repo-serve-a (via edge-gw-a)" },
    { type = "out", proto = "tcp", dport = "443", dest = "10.90.101.12", comment = "step-ca ca-a: client certificate (via edge-gw-a)" },
    { type = "out", proto = "tcp", dport = tostring(local.sec_ports.a.port), dest = local.alloy_gw_a.ip, comment = "security receiver tenant A on alloy-gw-a" },
    { type = "out", proto = "tcp", dport = tostring(local.app_ports.a.port), dest = local.alloy_gw_a.ip, comment = "app-log receiver tenant A on alloy-gw-a" },
    { type = "in", proto = "tcp", dport = tostring(local.dmz.tenant_a_port), source = local.dmz.ip, comment = "public ingress: TLS passthrough from dmz-proxy-a (TLS ends here)" },
  ]
}

# --- probe-a-110 (platform token; never started by OpenTofu) --------------------------
resource "proxmox_virtual_environment_vm" "probe_a_110" {
  provider    = proxmox.site_a_platform
  node_name   = var.site_a_node
  vm_id       = local.site_a_vmids.probe_a_110
  name        = "probe-a-110"
  description = "cloud-ref spike: gateway-layer probe on VLAN 110, hypervisor firewall off by design (E-03). Powered by the probe token for drills only."
  tags        = ["cloud-ref", "spike", "probe"]
  pool_id     = "cloud-ref-platform"

  started         = false
  on_boot         = false
  stop_on_destroy = true

  clone {
    vm_id        = local.site_a_template_vmid
    full         = true
    datastore_id = var.site_a_vm_storage
  }

  cpu {
    type  = "x86-64-v3"
    cores = 1
  }
  memory {
    dedicated = 1024
  }
  operating_system {
    type = "l26"
  }
  serial_device {}
  vga {
    type = "serial0"
  }
  agent {
    enabled = true
    timeout = "5m"
  }

  # Same L2 as vnetta, via the platform token's vmbr90 grant: the tenant token has no say.
  network_device = [
    merge(local.nic, { bridge = "vmbr90", vlan_id = local.tenant_a.vlan }),
  ]

  initialization {
    datastore_id = var.site_a_vm_storage
    interface    = "ide2"
    ip_config {
      ipv4 {
        address = "10.90.110.250/24"
        gateway = local.tenant_a.gateway
      }
    }
    dns {
      # Explicit, or PVE copies the host's search domain (the operator's tailnet) into guests.
      domain  = "msp.internal"
      servers = [local.tenant_a.gateway]
    }
    user_account {
      username = "ops"
      keys     = [trimspace(var.vm_ssh_public_key)]
    }
  }

  lifecycle {
    # Drills start and stop it with the probe token; OpenTofu must not undo that.
    ignore_changes = [started]
  }
}

output "spike_site_a" {
  description = "Spike VMs on Site A."
  value = {
    edge_gw_a       = { vm_id = proxmox_virtual_environment_vm.edge_gw_a.vm_id, started = var.power_on }
    tenant_a_app_01 = { vm_id = proxmox_virtual_environment_vm.tenant_a_app_01.vm_id, ip = "10.90.110.21", firewall = module.tenant_a_app_01_firewall.ready }
    probe_a_110     = { vm_id = proxmox_virtual_environment_vm.probe_a_110.vm_id, ip = "10.90.110.250" }
  }
}
