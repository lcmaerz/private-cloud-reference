# Tenant B (C2) on Site A, VLAN 120 (card sec-receivers): provisioned with tenant B's own token
# (tofu-tenant-b, pool cloud-ref-tenant-b, the only ACL on vnettb), so neither tenant's token
# reaches the other's VMs or VNet (INV-02).

locals {
  tenant_b = {
    vlan    = 120
    vnet    = "vnettb"
    gateway = "10.90.120.1"
    ip      = "10.90.120.21"
  }
}

resource "proxmox_virtual_environment_vm" "tenant_b_app_01" {
  provider    = proxmox.site_a_tenant_b
  node_name   = var.site_a_node
  vm_id       = local.site_a_vmids.tenant_b_app_01
  name        = "tenant-b-app-01"
  description = "cloud-ref: tenant B (C2) workload."
  tags        = ["cloud-ref", "tenant-b", "c2", "tier-tenant"]
  pool_id     = "cloud-ref-tenant-b"

  started         = var.power_on
  on_boot         = true
  stop_on_destroy = true
  lifecycle {
    ignore_changes = [startup] # set by the host-admin startup stage (F-23)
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
    merge(local.nic, { bridge = local.tenant_b.vnet, firewall = true }),
  ]

  initialization {
    datastore_id = var.site_a_vm_storage
    interface    = "ide2"
    upgrade      = false # no egress (INV-05, F-21)
    ip_config {
      ipv4 {
        address = "${local.tenant_b.ip}/24"
        gateway = local.tenant_b.gateway
      }
    }
    dns {
      domain  = "msp.internal"
      servers = [local.tenant_b.gateway]
    }
    user_account {
      username = "ops"
      keys     = [trimspace(var.vm_ssh_public_key)]
    }
  }
}

module "tenant_b_app_01_firewall" {
  source    = "./modules/vm-firewall"
  providers = { proxmox = proxmox.site_a_tenant_b }

  node_name = var.site_a_node
  vm_id     = proxmox_virtual_environment_vm.tenant_b_app_01.vm_id
  instance  = proxmox_virtual_environment_vm.tenant_b_app_01.network_device[0].mac_address
  addresses = [local.tenant_b.ip]
  rules = [
    { type = "in", proto = "tcp", dport = "22", source = local.tenant_b.gateway, comment = "SSH via edge-gw-a (Ansible ProxyJump)" },
    { type = "out", proto = "udp", dport = "53", dest = local.tenant_b.gateway, comment = "DNS on edge-gw-a" },
    { type = "out", proto = "tcp", dport = "53", dest = local.tenant_b.gateway, comment = "DNS on edge-gw-a" },
    { type = "out", proto = "udp", dport = "123", dest = local.tenant_b.gateway, comment = "NTP on edge-gw-a" },
    { type = "out", proto = "tcp", dport = "80", dest = "10.90.101.11", comment = "package mirror repo-serve-a (via edge-gw-a)" },
    { type = "out", proto = "tcp", dport = "443", dest = "10.90.101.12", comment = "step-ca ca-a: client certificate (via edge-gw-a)" },
    { type = "out", proto = "tcp", dport = tostring(local.sec_ports.b.port), dest = local.alloy_gw_a.ip, comment = "security receiver tenant B on alloy-gw-a" },
    { type = "out", proto = "tcp", dport = tostring(local.app_ports.b.port), dest = local.alloy_gw_a.ip, comment = "app-log receiver tenant B on alloy-gw-a" }, { type = "in", proto = "tcp", dport = tostring(local.dmz.tenant_b_port), source = local.dmz.ip, comment = "public ingress: plain HTTP from dmz-proxy-a (TLS ends at the proxy, C2)" },
  ]
}
