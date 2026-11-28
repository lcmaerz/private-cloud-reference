output "ready" {
  description = "Set once ipfilter-net0, the rules and the options exist; VMs gate power-on on it."
  value       = proxmox_virtual_environment_firewall_options.this.id
}
