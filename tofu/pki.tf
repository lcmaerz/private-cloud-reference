# Per-site step-ca intermediates (card pki-split, S-02): ca-a on Site A VLAN 101, ca-b on
# Site B VLAN 201, each renewing its own site locally so one site's outage cannot expire the
# other's certificates. The offline root stays on the operator workstation
# (lab/workstation/pki-root.sh); the intermediates' keys are generated on these VMs
# (playbooks/pki.yml). Platform token, platform pool, first boot two-phase (run.sh up).

locals {
  ca_vms = {
    a = { vmid = local.site_a_vmids.ca_a, vlan = 101, template = local.site_a_template_vmid }
    b = { vmid = local.site_b_vmids.ca_b, vlan = 201, template = local.site_b_template_vmid }
  }
}

resource "proxmox_virtual_environment_vm" "ca_a" {
  provider    = proxmox.site_a_platform
  node_name   = var.site_a_node
  vm_id       = local.ca_vms.a.vmid
  name        = "ca-a"
  description = "cloud-ref: step-ca intermediate A (Site A)."
  tags        = ["cloud-ref", "platform", "ca", "tier-platform"]
  pool_id     = "cloud-ref-platform"

  started         = var.power_on
  on_boot         = true
  stop_on_destroy = true
  lifecycle {
    ignore_changes = [startup] # set by the host-admin startup stage (F-23)
  }

  clone {
    vm_id        = local.ca_vms.a.template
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

  network_device = [
    merge(local.nic, { bridge = "vmbr90", vlan_id = local.ca_vms.a.vlan, firewall = true }),
  ]

  initialization {
    datastore_id = var.site_a_vm_storage
    interface    = "ide2"
    upgrade      = false # no egress (INV-05)
    ip_config {
      ipv4 {
        address = "10.90.${local.ca_vms.a.vlan}.12/24"
        gateway = "10.90.${local.ca_vms.a.vlan}.1"
      }
    }
    dns {
      domain  = "msp.internal"
      servers = ["10.90.${local.ca_vms.a.vlan}.1"]
    }
    user_account {
      username = "ops"
      keys     = [trimspace(var.vm_ssh_public_key)]
    }
  }
}

module "ca_a_firewall" {
  source    = "./modules/vm-firewall"
  providers = { proxmox = proxmox.site_a_platform }

  node_name = var.site_a_node
  vm_id     = proxmox_virtual_environment_vm.ca_a.vm_id
  instance  = proxmox_virtual_environment_vm.ca_a.network_device[0].mac_address
  addresses = ["10.90.${local.ca_vms.a.vlan}.12"]
  rules = [
    { type = "in", proto = "tcp", dport = "443", source = "10.90.${local.ca_vms.a.vlan}.0/24", comment = "step-ca for its own VLAN (platform hosts, edge-gw-a)" },
    { type = "in", proto = "tcp", dport = "443", source = "10.90.110.0/24", comment = "step-ca for tenant A's agents (via edge-gw-a)" },
    { type = "in", proto = "tcp", dport = "443", source = "10.90.120.0/24", comment = "step-ca for tenant B's agents (via edge-gw-a)" },
    { type = "in", proto = "tcp", dport = "443", source = "10.90.102.10", comment = "step-ca for dmz-proxy-a (host and alloy certificates)" },
    { type = "in", proto = "tcp", dport = "22", source = "10.90.${local.ca_vms.a.vlan}.1", comment = "SSH via edge-gw-a (Ansible jump)" },
    { type = "out", proto = "udp", dport = "53", dest = "10.90.${local.ca_vms.a.vlan}.1", comment = "DNS on edge-gw-a" },
    { type = "out", proto = "tcp", dport = "53", dest = "10.90.${local.ca_vms.a.vlan}.1", comment = "DNS on edge-gw-a" },
    { type = "out", proto = "udp", dport = "123", dest = "10.90.${local.ca_vms.a.vlan}.1", comment = "NTP on edge-gw-a" },
    { type = "out", proto = "tcp", dport = "80", dest = "10.90.101.11", comment = "package mirror repo-serve-a" },
    { type = "out", proto = "tcp", dport = tostring(local.platform_metrics.a.port), dest = local.alloy_gw_a.ip, comment = "platform metrics to alloy-gw-a" },
  ]
}

resource "proxmox_virtual_environment_vm" "ca_b" {
  provider    = proxmox.site_b_platform
  node_name   = var.site_b_node
  vm_id       = local.ca_vms.b.vmid
  name        = "ca-b"
  description = "cloud-ref: step-ca intermediate B (Site B)."
  tags        = ["cloud-ref", "platform", "ca", "tier-platform"]
  pool_id     = "cloud-ref-platform"

  started         = var.power_on
  on_boot         = true
  stop_on_destroy = true
  lifecycle {
    ignore_changes = [startup] # set by the host-admin startup stage (F-23)
  }

  clone {
    vm_id        = local.ca_vms.b.template
    full         = true
    datastore_id = var.site_b_vm_storage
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

  network_device = [
    merge(local.nic, { bridge = "vmbr90", vlan_id = local.ca_vms.b.vlan, firewall = true }),
  ]

  initialization {
    datastore_id = var.site_b_vm_storage
    interface    = "ide2"
    upgrade      = false # no egress (INV-05)
    ip_config {
      ipv4 {
        address = "10.90.${local.ca_vms.b.vlan}.12/24"
        gateway = "10.90.${local.ca_vms.b.vlan}.1"
      }
    }
    dns {
      domain  = "msp.internal"
      servers = ["10.90.${local.ca_vms.b.vlan}.1"]
    }
    user_account {
      username = "ops"
      keys     = [trimspace(var.vm_ssh_public_key)]
    }
  }
}

module "ca_b_firewall" {
  source    = "./modules/vm-firewall"
  providers = { proxmox = proxmox.site_b_platform }

  node_name = var.site_b_node
  vm_id     = proxmox_virtual_environment_vm.ca_b.vm_id
  instance  = proxmox_virtual_environment_vm.ca_b.network_device[0].mac_address
  addresses = ["10.90.${local.ca_vms.b.vlan}.12"]
  rules = [
    { type = "in", proto = "tcp", dport = "443", source = "10.90.${local.ca_vms.b.vlan}.0/24", comment = "step-ca for its own VLAN (platform hosts, edge-gw-b)" },
    { type = "in", proto = "tcp", dport = "443", source = local.dmz_b.ip, comment = "step-ca for dmz-proxy-b (host and alloy certificates)" },
    { type = "in", proto = "tcp", dport = "22", source = "10.90.${local.ca_vms.b.vlan}.1", comment = "SSH via edge-gw-b (Ansible jump)" },
    { type = "out", proto = "udp", dport = "53", dest = "10.90.${local.ca_vms.b.vlan}.1", comment = "DNS on edge-gw-b" },
    { type = "out", proto = "tcp", dport = "53", dest = "10.90.${local.ca_vms.b.vlan}.1", comment = "DNS on edge-gw-b" },
    { type = "out", proto = "udp", dport = "123", dest = "10.90.${local.ca_vms.b.vlan}.1", comment = "NTP on edge-gw-b" },
    { type = "out", proto = "tcp", dport = "80", dest = "10.90.101.11", comment = "the mirror's grafana repo only (over wg0)" },
    { type = "out", proto = "tcp", dport = tostring(local.platform_metrics.b.port), dest = local.obs_core_b.ip, comment = "platform metrics to obs-core-b" },
  ]
}
