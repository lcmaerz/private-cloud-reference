# Site B guest side (card site-b-base): edge-gw-b. Same shape as edge-gw-a, two differences:
#   - its WAN is a LAN address behind the operator's router (Site B has one public IPv4);
#     the router forwards udp/<site_b_wg0_port> to it (lab/router/mikrotik-edge-gw-b.rsc.example)
#   - its WAN NIC's hypervisor firewall keeps it off the rest of that LAN: outbound it may
#     reach the LAN gateway and public addresses, no other private range
# Two-phase first boot like Site A (power_on); boot order from the tier tag (startup stage).

locals {
  site_b_template_vmid = 8290
  site_b_vmid_range    = [8200, 8299]
  site_b_vmids = {
    edge_gw_b   = 8201
    dmz_proxy_b = 8202
    obs_core_b  = 8210
    ca_b        = 8212
  }
}

resource "terraform_data" "site_b_vmid_range" {
  input = local.site_b_vmids
  lifecycle {
    precondition {
      condition     = alltrue([for id in values(local.site_b_vmids) : id >= local.site_b_vmid_range[0] && id <= local.site_b_vmid_range[1]])
      error_message = "Site B VMIDs must be in 8200-8299."
    }
  }
}

resource "proxmox_virtual_environment_vm" "edge_gw_b" {
  provider    = proxmox.site_b_platform
  node_name   = var.site_b_node
  vm_id       = local.site_b_vmids.edge_gw_b
  name        = "edge-gw-b"
  description = "cloud-ref: Site B edge gateway (nftables, wg0, DNS, NTP)."
  tags        = ["cloud-ref", "platform", "tier-edge"]
  pool_id     = "cloud-ref-platform"

  started         = var.power_on
  on_boot         = true
  stop_on_destroy = true

  lifecycle {
    # Set by the host-admin `startup` stage from the tier tag (F-23).
    ignore_changes = [startup]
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
    wait_for_ip {
      disabled = true
    }
  }

  network_device = [
    # eth0: WAN on vmbr0 (the Site B LAN, behind the router).
    merge(local.nic, { bridge = "vmbr0", firewall = true }),
    # eth1: trunk on vmbr90 for the Site B VLANs; nftables on the gateway is the filter.
    merge(local.nic, { bridge = "vmbr90", trunks = "201;202;210;220" }),
  ]

  initialization {
    datastore_id = var.site_b_vm_storage
    interface    = "ide2"
    ip_config {
      ipv4 {
        address = var.site_b_edge_wan_address
        gateway = var.site_b_edge_wan_gateway
      }
    }
    dns {
      # Explicit, or PVE copies the host's search domain (the operator's tailnet) into guests.
      domain  = "msp.internal"
      servers = ["9.9.9.9", "149.112.112.112"]
    }
    user_account {
      username = "ops"
      keys     = [trimspace(var.vm_ssh_public_key)]
    }
  }
}

# edge-gw-b's WAN NIC. In: wg0 only (plus the temporary Day-0 SSH from the workstation on
# the LAN). Out: the LAN gateway, then nothing else private (the operator's home devices),
# then the internet. Replies to inbound flows pass as established traffic.
module "edge_gw_b_wan_firewall" {
  source    = "./modules/vm-firewall"
  providers = { proxmox = proxmox.site_b_platform }

  node_name     = var.site_b_node
  vm_id         = proxmox_virtual_environment_vm.edge_gw_b.vm_id
  instance      = proxmox_virtual_environment_vm.edge_gw_b.network_device[0].mac_address
  addresses     = [split("/", var.site_b_edge_wan_address)[0]]
  output_policy = "ACCEPT"
  rules = concat(
    [{ type = "in", proto = "udp", dport = tostring(var.site_b_wg0_port), comment = "wg0 (Plane 2/3), forwarded by the router" }],
    var.edge_b_day0_ssh ? [{ type = "in", proto = "tcp", dport = "22", source = var.operator_lan_ip, comment = "TEMPORARY Day-0 SSH from the workstation on the LAN (edge_b_day0_ssh)" }] : [],
    # Public ingress (dmz-ingress-site-b): the router forwards tcp/443 here; edge-gw-b DNATs it to
    # dmz-proxy-b. Closed unless SITE_B_INGRESS_OPEN=1 in .env.
    var.site_b_ingress_open ? [{ type = "in", proto = "tcp", dport = "443", comment = "public HTTPS ingress -> dmz-proxy-b (site_b_ingress_open)" }] : [],
    [
      { type = "out", dest = var.site_b_edge_wan_gateway, comment = "LAN gateway (router)" },
      { type = "out", action = "DROP", dest = "10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,169.254.0.0/16,100.64.0.0/10", comment = "nothing else private: not the operator's LAN" },
    ],
  )
}

output "site_b" {
  description = "Site B guest side."
  value = {
    edge_gw_b = { vm_id = proxmox_virtual_environment_vm.edge_gw_b.vm_id, started = var.power_on }
  }
}
