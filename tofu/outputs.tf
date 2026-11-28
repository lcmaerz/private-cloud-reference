# topology_contract: the only interface between OpenTofu and Ansible (INV-03, DEC-04).
# config/inventory/tofu_inventory.py reads it; there is no static hosts.ini. Bump
# schema_version on any breaking change and teach the inventory the new version.
#
# Per host:
#   site        a | b
#   role        edge_gw | app | probe | ...       -> group role_<role>
#   tenant      tenant id (a, b, ...) or null     -> group tenant_<tenant>
#   data_class  c1..c4 or null                    -> group dataclass_<class>
#   address     where Ansible connects
#   jump        name of the host to ProxyJump through, or null (edge gateways: reached on wg0)
#   vm_id       PVE VMID

locals {
  topology_contract = {
    schema_version = 1
    hosts = {
      (proxmox_virtual_environment_vm.edge_gw_a.name) = {
        site       = "a"
        role       = "edge_gw"
        tenant     = null
        data_class = null
        address    = "10.90.254.1" # wg0, Plane 2 (section 5)
        jump       = null
        vm_id      = proxmox_virtual_environment_vm.edge_gw_a.vm_id
      }
      (proxmox_virtual_environment_vm.tenant_a_app_01.name) = {
        site       = "a"
        role       = "app"
        tenant     = "a"
        data_class = "c3"
        address    = "10.90.110.21"
        jump       = proxmox_virtual_environment_vm.edge_gw_a.name
        vm_id      = proxmox_virtual_environment_vm.tenant_a_app_01.vm_id
      }
      (proxmox_virtual_environment_vm.probe_a_110.name) = {
        site       = "a"
        role       = "probe"
        tenant     = null
        data_class = null
        address    = "10.90.110.250"
        jump       = proxmox_virtual_environment_vm.edge_gw_a.name
        vm_id      = proxmox_virtual_environment_vm.probe_a_110.vm_id
      }
    }
  }
}

output "topology_contract" {
  description = "Hosts, their groups and how Ansible reaches them (schema_version 1)."
  value       = local.topology_contract

  precondition {
    condition = alltrue([
      for name, h in local.topology_contract.hosts :
      h.jump == null || contains(keys(local.topology_contract.hosts), coalesce(h.jump, "-"))
    ])
    error_message = "Every jump must name a host in the contract."
  }
}
