# DMZ ingress, Site A (card dmz-ingress, S-03, v0.2). VLAN 102 on edge-gw-a's trunk holds one
# reverse proxy. edge-gw-a DNATs tcp/443 from the internet to it (the WAN NIC's hypervisor
# firewall admits 443 only with site_a_ingress_open). The proxy routes by SNI:
#  - C3 (tenant A): TLS passthrough to the tenant VM, which holds the only copy of its key;
#  - C2 (tenant B): TLS ends on the proxy (its own key), plain HTTP to the tenant VM.
# The proxy reaches nothing else but the mirror, ca-a and its metrics receiver (no WAN).

locals {
  dmz = {
    vlan          = 102
    ip            = "10.90.102.10"
    gw            = "10.90.102.1"
    tenant_a_port = 8443 # TLS (with PROXY protocol v2) on tenant-a-app-01
    tenant_b_port = 8008 # HTTP on tenant-b-app-01
  }
}

resource "proxmox_virtual_environment_vm" "dmz_proxy_a" {
  provider    = proxmox.site_a_platform
  node_name   = var.site_a_node
  vm_id       = local.site_a_vmids.dmz_proxy_a
  name        = "dmz-proxy-a"
  description = "cloud-ref: Site A DMZ reverse proxy (SNI routing; passthrough for C3)."
  tags        = ["cloud-ref", "platform", "dmz", "tier-platform"]
  pool_id     = "cloud-ref-platform"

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
    merge(local.nic, { bridge = "vmbr90", vlan_id = local.dmz.vlan, firewall = true }),
  ]

  initialization {
    datastore_id = var.site_a_vm_storage
    interface    = "ide2"
    upgrade      = false
    ip_config {
      ipv4 {
        address = "${local.dmz.ip}/24"
        gateway = local.dmz.gw
      }
    }
    dns {
      domain  = "msp.internal"
      servers = [local.dmz.gw]
    }
    user_account {
      username = "ops"
      keys     = [trimspace(var.vm_ssh_public_key)]
    }
  }
}

module "dmz_proxy_a_firewall" {
  source    = "./modules/vm-firewall"
  providers = { proxmox = proxmox.site_a_platform }

  node_name = var.site_a_node
  vm_id     = proxmox_virtual_environment_vm.dmz_proxy_a.vm_id
  instance  = proxmox_virtual_environment_vm.dmz_proxy_a.network_device[0].mac_address
  addresses = [local.dmz.ip]
  rules = [
    { type = "in", proto = "tcp", dport = "443", comment = "public HTTPS (DNAT on edge-gw-a; client addresses kept)" },
    { type = "in", proto = "tcp", dport = "22", source = local.dmz.gw, comment = "SSH via edge-gw-a (Ansible jump)" },
    { type = "out", proto = "tcp", dport = tostring(local.dmz.tenant_a_port), dest = "10.90.110.21", comment = "tenant A: TLS passthrough" },
    { type = "out", proto = "tcp", dport = tostring(local.dmz.tenant_b_port), dest = local.tenant_b.ip, comment = "tenant B: HTTP after TLS termination" },
    { type = "out", proto = "tcp", dport = "80", dest = "10.90.101.11", comment = "package mirror repo-serve-a" },
    { type = "out", proto = "tcp", dport = "443", dest = "10.90.101.12", comment = "step-ca ca-a (host and alloy certificates)" },
    { type = "out", proto = "tcp", dport = tostring(local.platform_metrics.a.port), dest = local.alloy_gw_a.ip, comment = "platform metrics to alloy-gw-a" },
    { type = "out", proto = "udp", dport = "53", dest = local.dmz.gw, comment = "DNS on edge-gw-a" },
    { type = "out", proto = "tcp", dport = "53", dest = local.dmz.gw, comment = "DNS on edge-gw-a" },
    { type = "out", proto = "udp", dport = "123", dest = local.dmz.gw, comment = "NTP on edge-gw-a" },
  ]
}
