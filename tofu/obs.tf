# Security log path (card sec-receivers): alloy-gw-a (Site A, VLAN 101) runs one receiver per
# tenant, scrubs and forwards over wg0 to obs-core-b (Site B, VLAN 201), whose Nginx maps the
# client certificate to one Loki OrgID (write only); Loki listens on loopback. Platform token,
# platform pool, first boot two-phase (run.sh up). Playbook: playbooks/obs.yml.

locals {
  alloy_gw_a = { vmid = local.site_a_vmids.alloy_gw_a, ip = "10.90.101.10", gw = "10.90.101.1" }
  obs_core_b = { vmid = local.site_b_vmids.obs_core_b, ip = "10.90.201.10", gw = "10.90.201.1" }
  # Receiver ports per tenant on alloy-gw-a (section 6); edge-gw-a pins VLAN -> port.
  # 4318x: security pipeline (auditd, yara); 4317x: application logs.
  sec_ports = { a = { port = 43181, net = "10.90.110.0/24" }, b = { port = 43182, net = "10.90.120.0/24" } }
  app_ports = { a = { port = 43171, net = "10.90.110.0/24" }, b = { port = 43172, net = "10.90.120.0/24" } }
  # Platform metrics (metrics-coverage): each site's platform hosts push to their own site's
  # collector, alloy-gw-a (Site A) and obs-core-b (Site B), from their platform VLAN only.
  platform_metrics = { a = { port = 43190, net = "10.90.101.0/24" }, b = { port = 43290, net = "10.90.201.0/24" } }
  # Dead-man monitor (obs-metrics): hc-ping.com's addresses, the only internet destination of
  # alloy-gw-a and obs-core-b. Keep in sync with playbooks/vars/deadman.yml.
  deadman_ips = "159.69.66.229,176.9.71.146,178.63.26.145,188.40.122.95"
  # Paging channel (ntfy-selfhost): the self-hosted ntfy box, publish port 8443, obs-core-b only.
}

resource "proxmox_virtual_environment_vm" "alloy_gw_a" {
  provider    = proxmox.site_a_platform
  node_name   = var.site_a_node
  vm_id       = local.alloy_gw_a.vmid
  name        = "alloy-gw-a"
  description = "cloud-ref: per-tenant telemetry receivers, scrubbing, forwarding to obs-core-b."
  tags        = ["cloud-ref", "platform", "alloy", "tier-alloy"]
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
    merge(local.nic, { bridge = "vmbr90", vlan_id = 101, firewall = true }),
  ]

  initialization {
    datastore_id = var.site_a_vm_storage
    interface    = "ide2"
    upgrade      = false # no egress (INV-05)
    ip_config {
      ipv4 {
        address = "${local.alloy_gw_a.ip}/24"
        gateway = local.alloy_gw_a.gw
      }
    }
    dns {
      domain  = "msp.internal"
      servers = [local.alloy_gw_a.gw]
    }
    user_account {
      username = "ops"
      keys     = [trimspace(var.vm_ssh_public_key)]
    }
  }
}

module "alloy_gw_a_firewall" {
  source    = "./modules/vm-firewall"
  providers = { proxmox = proxmox.site_a_platform }

  node_name = var.site_a_node
  vm_id     = proxmox_virtual_environment_vm.alloy_gw_a.vm_id
  instance  = proxmox_virtual_environment_vm.alloy_gw_a.network_device[0].mac_address
  addresses = [local.alloy_gw_a.ip]
  rules = concat(
    [for t, p in local.sec_ports : { type = "in", proto = "tcp", dport = tostring(p.port), source = p.net, comment = "security receiver tenant ${t}: its VLAN only" }],
    [for t, p in local.app_ports : { type = "in", proto = "tcp", dport = tostring(p.port), source = p.net, comment = "app-log receiver tenant ${t}: its VLAN only" }],
    [{ type = "in", proto = "tcp", dport = tostring(local.platform_metrics.a.port), source = local.platform_metrics.a.net, comment = "platform metrics receiver: Site A platform VLAN only" }],
    [{ type = "in", proto = "tcp", dport = tostring(local.platform_metrics.a.port), source = "10.90.102.10", comment = "platform metrics receiver: dmz-proxy-a" }],
    [
      { type = "in", proto = "tcp", dport = "22", source = local.alloy_gw_a.gw, comment = "SSH via edge-gw-a (Ansible jump)" },
      { type = "out", proto = "tcp", dport = "443", dest = local.obs_core_b.ip, comment = "push to obs-core-b (over wg0)" },
      { type = "out", proto = "tcp", dport = "443", dest = local.deadman_ips, comment = "dead-man pings (hc-ping.com)" },
      { type = "out", proto = "tcp", dport = "9100", dest = "10.90.254.21", comment = "scrape pve-site-a's node exporter (its wg0 peer link)" },
      { type = "out", proto = "tcp", dport = "443", dest = "10.90.101.12", comment = "step-ca ca-a" },
      { type = "out", proto = "tcp", dport = "80", dest = "10.90.101.11", comment = "package mirror repo-serve-a" },
      { type = "out", proto = "udp", dport = "53", dest = local.alloy_gw_a.gw, comment = "DNS on edge-gw-a" },
      { type = "out", proto = "tcp", dport = "53", dest = local.alloy_gw_a.gw, comment = "DNS on edge-gw-a" },
      { type = "out", proto = "udp", dport = "123", dest = local.alloy_gw_a.gw, comment = "NTP on edge-gw-a" },
    ],
  )
}

resource "proxmox_virtual_environment_vm" "obs_core_b" {
  provider    = proxmox.site_b_platform
  node_name   = var.site_b_node
  vm_id       = local.obs_core_b.vmid
  name        = "obs-core-b"
  description = "cloud-ref: Nginx mTLS write-only proxy, Loki on loopback (Site B)."
  tags        = ["cloud-ref", "platform", "obs", "tier-platform"]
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
    cores = 2
  }
  memory {
    dedicated = 4096
  }
  disk {
    datastore_id = var.site_b_vm_storage
    interface    = "scsi0"
    size         = 40 # GiB: Loki chunks and index
    discard      = "on"
    iothread     = true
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
    merge(local.nic, { bridge = "vmbr90", vlan_id = 201, firewall = true }),
  ]

  initialization {
    datastore_id = var.site_b_vm_storage
    interface    = "ide2"
    upgrade      = false # no egress (INV-05)
    ip_config {
      ipv4 {
        address = "${local.obs_core_b.ip}/24"
        gateway = local.obs_core_b.gw
      }
    }
    dns {
      domain  = "msp.internal"
      servers = [local.obs_core_b.gw]
    }
    user_account {
      username = "ops"
      keys     = [trimspace(var.vm_ssh_public_key)]
    }
  }
}

module "obs_core_b_firewall" {
  source    = "./modules/vm-firewall"
  providers = { proxmox = proxmox.site_b_platform }

  node_name = var.site_b_node
  vm_id     = proxmox_virtual_environment_vm.obs_core_b.vm_id
  instance  = proxmox_virtual_environment_vm.obs_core_b.network_device[0].mac_address
  addresses = [local.obs_core_b.ip]
  rules = [
    { type = "in", proto = "tcp", dport = "443", source = local.alloy_gw_a.ip, comment = "pushes from alloy-gw-a (over wg0)" },
    { type = "in", proto = "tcp", dport = tostring(local.platform_metrics.b.port), source = local.platform_metrics.b.net, comment = "platform metrics receiver: Site B platform VLAN only" },
    { type = "in", proto = "tcp", dport = tostring(local.platform_metrics.b.port), source = local.dmz_b.ip, comment = "platform metrics receiver: dmz-proxy-b" },
    { type = "in", proto = "tcp", dport = "22", source = local.obs_core_b.gw, comment = "SSH via edge-gw-b (Ansible jump)" },
    { type = "out", proto = "tcp", dport = "443", dest = "10.90.201.12", comment = "step-ca ca-b" },
    { type = "out", proto = "tcp", dport = "443", dest = local.deadman_ips, comment = "dead-man pings (hc-ping.com)" },
    { type = "out", proto = "tcp", dport = "8443", dest = var.ntfy_public_ip, comment = "paging (self-hosted ntfy)" },
    { type = "out", proto = "tcp", dport = "9100", dest = "10.90.254.22,10.90.252.20,10.90.252.21", comment = "scrape pve-site-b, pbs-b, audit-sink-b (host's wg0 peer link)" },
    { type = "out", proto = "tcp", dport = "80", dest = "10.90.101.11", comment = "package mirror repo-serve-a (over wg0)" },
    { type = "out", proto = "udp", dport = "53", dest = local.obs_core_b.gw, comment = "DNS on edge-gw-b" },
    { type = "out", proto = "tcp", dport = "53", dest = local.obs_core_b.gw, comment = "DNS on edge-gw-b" },
    { type = "out", proto = "udp", dport = "123", dest = local.obs_core_b.gw, comment = "NTP on edge-gw-b" },
  ]
}
