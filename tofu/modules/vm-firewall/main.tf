# Per-VM hypervisor firewall (INV-05, E-02): the independent second layer under edge-gw.
#
# VMs get no auto-populated IP set, so ipfilter-net0 is created here, and the options that
# switch on ipfilter depend on it: ipfilter with an empty set would leave the guest without
# network. The VM itself must be created stopped and started only after this module has
# applied (two-phase apply with power_on), so it never boots unfiltered.

resource "proxmox_virtual_environment_firewall_ipset" "ipfilter" {
  node_name = var.node_name
  vm_id     = var.vm_id
  name      = "ipfilter-net0"
  comment   = "cloud-ref: addresses net0 may use"

  dynamic "cidr" {
    for_each = var.addresses
    content {
      name = cidr.value
    }
  }
}

resource "proxmox_virtual_environment_firewall_rules" "allow" {
  node_name = var.node_name
  vm_id     = var.vm_id

  dynamic "rule" {
    for_each = var.rules
    content {
      type    = rule.value.type
      action  = "ACCEPT"
      proto   = rule.value.proto
      dport   = rule.value.dport
      source  = rule.value.source
      dest    = rule.value.dest
      comment = rule.value.comment
      iface   = "net0"
    }
  }
}

resource "proxmox_virtual_environment_firewall_options" "this" {
  node_name     = var.node_name
  vm_id         = var.vm_id
  enabled       = true
  ipfilter      = true
  macfilter     = true
  dhcp          = false
  ndp           = false
  radv          = false
  input_policy  = var.input_policy
  output_policy = var.output_policy

  depends_on = [
    proxmox_virtual_environment_firewall_ipset.ipfilter,
    proxmox_virtual_environment_firewall_rules.allow,
  ]
}
