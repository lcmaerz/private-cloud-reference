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
#   wg0_port      edge gateways only: wg0 listen port (= the public port; additive, still schema 1)
#   wg0_endpoint  edge gateways only: host:port where the other wg0 peers reach it (additive
#                 field, still schema 1; public addresses live in the encrypted state only)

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
        wg0_port   = var.site_a_wg0_port
        # Own bridged public IPv4.
        wg0_endpoint = "${split("/", var.site_a_edge_wan_address)[0]}:${var.site_a_wg0_port}"
      }
      (proxmox_virtual_environment_vm.edge_gw_b.name) = {
        site       = "b"
        role       = "edge_gw"
        tenant     = null
        data_class = null
        address    = "10.90.254.2"
        jump       = null
        vm_id      = proxmox_virtual_environment_vm.edge_gw_b.vm_id
        wg0_port   = var.site_b_wg0_port
        # Behind the Site B router: its public address, the same port forwarded.
        wg0_endpoint = "${var.site_b_public_ip}:${var.site_b_wg0_port}"
      }
      (proxmox_virtual_environment_vm.ca_a.name) = {
        site       = "a"
        role       = "ca"
        tenant     = null
        data_class = null
        address    = "10.90.101.12"
        jump       = proxmox_virtual_environment_vm.edge_gw_a.name
        vm_id      = proxmox_virtual_environment_vm.ca_a.vm_id
      }
      (proxmox_virtual_environment_vm.repo["sync"].name) = {
        site       = "a"
        role       = "repo_sync"
        tenant     = null
        data_class = null
        address    = "10.90.101.13"
        jump       = proxmox_virtual_environment_vm.edge_gw_a.name
        vm_id      = proxmox_virtual_environment_vm.repo["sync"].vm_id
      }
      (proxmox_virtual_environment_vm.repo["serve"].name) = {
        site       = "a"
        role       = "repo_serve"
        tenant     = null
        data_class = null
        address    = "10.90.101.11"
        jump       = proxmox_virtual_environment_vm.edge_gw_a.name
        vm_id      = proxmox_virtual_environment_vm.repo["serve"].vm_id
      }
      (proxmox_virtual_environment_vm.ca_b.name) = {
        site       = "b"
        role       = "ca"
        tenant     = null
        data_class = null
        address    = "10.90.201.12"
        jump       = proxmox_virtual_environment_vm.edge_gw_b.name
        vm_id      = proxmox_virtual_environment_vm.ca_b.vm_id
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
      (proxmox_virtual_environment_vm.tenant_b_app_01.name) = {
        site       = "a"
        role       = "app"
        tenant     = "b"
        data_class = "c2"
        address    = local.tenant_b.ip
        jump       = proxmox_virtual_environment_vm.edge_gw_a.name
        vm_id      = proxmox_virtual_environment_vm.tenant_b_app_01.vm_id
      }
      (proxmox_virtual_environment_vm.alloy_gw_a.name) = {
        site       = "a"
        role       = "alloy_gw"
        tenant     = null
        data_class = null
        address    = local.alloy_gw_a.ip
        jump       = proxmox_virtual_environment_vm.edge_gw_a.name
        vm_id      = proxmox_virtual_environment_vm.alloy_gw_a.vm_id
      }
      (proxmox_virtual_environment_vm.obs_core_b.name) = {
        site       = "b"
        role       = "obs_core"
        tenant     = null
        data_class = null
        address    = local.obs_core_b.ip
        jump       = proxmox_virtual_environment_vm.edge_gw_b.name
        vm_id      = proxmox_virtual_environment_vm.obs_core_b.vm_id
      }
      (proxmox_virtual_environment_vm.dmz_proxy_a.name) = {
        site       = "a"
        role       = "dmz_proxy"
        tenant     = null
        data_class = null
        address    = local.dmz.ip
        jump       = proxmox_virtual_environment_vm.edge_gw_a.name
        vm_id      = proxmox_virtual_environment_vm.dmz_proxy_a.vm_id
      }
      (proxmox_virtual_environment_vm.dmz_proxy_b.name) = {
        site       = "b"
        role       = "dmz_proxy"
        tenant     = null
        data_class = null
        address    = local.dmz_b.ip
        jump       = proxmox_virtual_environment_vm.edge_gw_b.name
        vm_id      = proxmox_virtual_environment_vm.dmz_proxy_b.vm_id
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
