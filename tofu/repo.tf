# Package mirror, Site A (card repo-split, R-02, V-06). repo-sync-a is the platform's only
# host with internet access (tcp/443, through edge-gw-a) and has no tenant ingress;
# repo-serve-a has no internet access and serves plain HTTP to the Site A VLANs. Data moves
# one way only: repo-sync-a pushes signed snapshots to repo-serve-a, whose SSH key for it is
# bound to a fixed receive command (playbooks/repo.yml).

locals {
  repo_vms = {
    sync  = { vmid = local.site_a_vmids.repo_sync_a, name = "repo-sync-a", ip = "10.90.101.13" }
    serve = { vmid = local.site_a_vmids.repo_serve_a, name = "repo-serve-a", ip = "10.90.101.11" }
  }
}

resource "proxmox_virtual_environment_vm" "repo" {
  for_each    = local.repo_vms
  provider    = proxmox.site_a_platform
  node_name   = var.site_a_node
  vm_id       = each.value.vmid
  name        = each.value.name
  description = "cloud-ref: package mirror (${each.key} side)."
  tags        = ["cloud-ref", "platform", "repo", "tier-platform"]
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
    merge(local.nic, { bridge = "vmbr90", vlan_id = 101, firewall = true }),
  ]

  initialization {
    datastore_id = var.site_a_vm_storage
    interface    = "ide2"
    upgrade      = false
    ip_config {
      ipv4 {
        address = "${each.value.ip}/24"
        gateway = "10.90.101.1"
      }
    }
    dns {
      domain  = "msp.internal"
      servers = ["10.90.101.1"]
    }
    user_account {
      username = "ops"
      keys     = [trimspace(var.vm_ssh_public_key)]
    }
  }
}

module "repo_sync_a_firewall" {
  source    = "./modules/vm-firewall"
  providers = { proxmox = proxmox.site_a_platform }

  node_name = var.site_a_node
  vm_id     = proxmox_virtual_environment_vm.repo["sync"].vm_id
  instance  = proxmox_virtual_environment_vm.repo["sync"].network_device[0].mac_address
  addresses = [local.repo_vms.sync.ip]
  rules = [
    { type = "in", proto = "tcp", dport = "22", source = "10.90.101.1", comment = "SSH via edge-gw-a (Ansible jump)" },
    { type = "out", proto = "tcp", dport = "443", comment = "HTTPS to the upstream mirrors (edge-gw-a forwards and counts it)" },
    { type = "out", proto = "tcp", dport = "22", dest = local.repo_vms.serve.ip, comment = "one-way push to repo-serve-a" },
    { type = "out", proto = "tcp", dport = "80", dest = local.repo_vms.serve.ip, comment = "the mirror's grafana repo only (Alloy agent)" },
    { type = "out", proto = "tcp", dport = tostring(local.platform_metrics.a.port), dest = local.alloy_gw_a.ip, comment = "platform metrics to alloy-gw-a" },
    { type = "out", proto = "udp", dport = "53", dest = "10.90.101.1", comment = "DNS on edge-gw-a (recursive view for this host only)" },
    { type = "out", proto = "tcp", dport = "53", dest = "10.90.101.1", comment = "DNS on edge-gw-a" },
    { type = "out", proto = "udp", dport = "123", dest = "10.90.101.1", comment = "NTP on edge-gw-a" },
  ]
}

module "repo_serve_a_firewall" {
  source    = "./modules/vm-firewall"
  providers = { proxmox = proxmox.site_a_platform }

  node_name = var.site_a_node
  vm_id     = proxmox_virtual_environment_vm.repo["serve"].vm_id
  instance  = proxmox_virtual_environment_vm.repo["serve"].network_device[0].mac_address
  addresses = [local.repo_vms.serve.ip]
  rules = [
    { type = "in", proto = "tcp", dport = "80", source = "10.90.96.0/19", comment = "package mirror for the Site A VLANs" },
    { type = "in", proto = "tcp", dport = "80", source = "10.90.201.10", comment = "package mirror for obs-core-b (Site B, over wg0)" },
    { type = "in", proto = "tcp", dport = "80", source = "10.90.201.12", comment = "grafana repo for ca-b (Site B, over wg0)" },
    { type = "in", proto = "tcp", dport = "80", source = "10.90.254.2", comment = "grafana repo for edge-gw-b (its wg0 address)" },
    { type = "in", proto = "tcp", dport = "80", source = "10.90.202.10", comment = "package mirror for dmz-proxy-b (Site B DMZ, over wg0)" },
    { type = "in", proto = "tcp", dport = "22", source = "10.90.101.1", comment = "SSH via edge-gw-a (Ansible jump)" },
    { type = "in", proto = "tcp", dport = "22", source = local.repo_vms.sync.ip, comment = "one-way push from repo-sync-a (forced command)" },
    { type = "out", proto = "tcp", dport = "443", dest = "10.90.101.12", comment = "step-ca ca-a (host and alloy certificates, renewal)" },
    { type = "out", proto = "tcp", dport = tostring(local.platform_metrics.a.port), dest = local.alloy_gw_a.ip, comment = "platform metrics to alloy-gw-a" },
    { type = "out", proto = "udp", dport = "53", dest = "10.90.101.1", comment = "DNS on edge-gw-a" },
    { type = "out", proto = "tcp", dport = "53", dest = "10.90.101.1", comment = "DNS on edge-gw-a" },
    { type = "out", proto = "udp", dport = "123", dest = "10.90.101.1", comment = "NTP on edge-gw-a" },
  ]
}
