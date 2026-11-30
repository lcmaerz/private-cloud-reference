# DMZ ingress, Site B (card dmz-ingress-site-b): the DR side of the public names. edge-gw-b DNATs
# tcp/443 (forwarded by the Site B router) to dmz-proxy-b, which routes like dmz-proxy-a but to
# the DR VLANs: tenant A (C3) passthrough to tenant-a-dr-01 (210), tenant B (C2) terminated here
# with the proxy's own key, HTTP to tenant-b-dr-01 (220). The DR VMs exist only after a failover
# restore (lab/workstation/failover.sh); until then their backends are closed.

locals {
  dmz_b = {
    vlan          = 202
    ip            = "10.90.202.10"
    gw            = "10.90.202.1"
    tenant_a_dr   = "10.90.210.21"
    tenant_b_dr   = "10.90.220.21"
    tenant_a_port = local.dmz.tenant_a_port
    tenant_b_port = local.dmz.tenant_b_port
  }
}

resource "proxmox_virtual_environment_vm" "dmz_proxy_b" {
  provider    = proxmox.site_b_platform
  node_name   = var.site_b_node
  vm_id       = local.site_b_vmids.dmz_proxy_b
  name        = "dmz-proxy-b"
  description = "cloud-ref: Site B DMZ reverse proxy (DR ingress) (SNI routing; passthrough for C3)."
  tags        = ["cloud-ref", "platform", "dmz", "tier-platform"]
  pool_id     = "cloud-ref-platform"

  started         = var.power_on
  on_boot         = true
  stop_on_destroy = true
  lifecycle {
    ignore_changes = [startup] # set by the host-admin startup stage (F-23)
  }

  clone {
    vm_id        = local.site_b_template_vmid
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
    merge(local.nic, { bridge = "vmbr90", vlan_id = local.dmz_b.vlan, firewall = true }),
  ]

  initialization {
    datastore_id = var.site_b_vm_storage
    interface    = "ide2"
    upgrade      = false
    ip_config {
      ipv4 {
        address = "${local.dmz_b.ip}/24"
        gateway = local.dmz_b.gw
      }
    }
    dns {
      domain  = "msp.internal"
      servers = [local.dmz_b.gw]
    }
    user_account {
      username = "ops"
      keys     = [trimspace(var.vm_ssh_public_key)]
    }
  }
}

module "dmz_proxy_b_firewall" {
  source    = "./modules/vm-firewall"
  providers = { proxmox = proxmox.site_b_platform }

  node_name = var.site_b_node
  vm_id     = proxmox_virtual_environment_vm.dmz_proxy_b.vm_id
  instance  = proxmox_virtual_environment_vm.dmz_proxy_b.network_device[0].mac_address
  addresses = [local.dmz_b.ip]
  rules = [
    { type = "in", proto = "tcp", dport = "443", comment = "public HTTPS (DNAT on edge-gw-b; client addresses kept)" },
    { type = "in", proto = "tcp", dport = "22", source = local.dmz_b.gw, comment = "SSH via edge-gw-b (Ansible jump)" },
    { type = "out", proto = "tcp", dport = tostring(local.dmz_b.tenant_a_port), dest = local.dmz_b.tenant_a_dr, comment = "tenant A DR: TLS passthrough" },
    { type = "out", proto = "tcp", dport = tostring(local.dmz_b.tenant_b_port), dest = local.dmz_b.tenant_b_dr, comment = "tenant B DR: HTTP after TLS termination" },
    { type = "out", proto = "tcp", dport = "80", dest = "10.90.101.11", comment = "package mirror repo-serve-a (Site A, over wg0)" },
    { type = "out", proto = "tcp", dport = "443", dest = "10.90.201.12", comment = "step-ca ca-b (host and alloy certificates)" },
    { type = "out", proto = "tcp", dport = tostring(local.platform_metrics.b.port), dest = local.obs_core_b.ip, comment = "platform metrics to obs-core-b" },
    { type = "out", proto = "udp", dport = "53", dest = local.dmz_b.gw, comment = "DNS on edge-gw-b" },
    { type = "out", proto = "tcp", dport = "53", dest = local.dmz_b.gw, comment = "DNS on edge-gw-b" },
    { type = "out", proto = "udp", dport = "123", dest = local.dmz_b.gw, comment = "NTP on edge-gw-b" },
  ]
}
