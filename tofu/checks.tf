# Provider smoke test: each token can read its own pool, which proves endpoint, token
# and ACLs without creating anything.

data "proxmox_virtual_environment_pool" "site_a_tenant" {
  provider = proxmox.site_a_tenant
  pool_id  = "cloud-ref"
}

data "proxmox_virtual_environment_pool" "site_a_platform" {
  provider = proxmox.site_a_platform
  pool_id  = "cloud-ref-platform"
}

output "site_a_pools" {
  description = "Pools each Site A token can read."
  value = {
    tenant   = data.proxmox_virtual_environment_pool.site_a_tenant.pool_id
    platform = data.proxmox_virtual_environment_pool.site_a_platform.pool_id
  }
}

data "proxmox_virtual_environment_pool" "site_b_tenant" {
  provider = proxmox.site_b_tenant
  pool_id  = "cloud-ref"
}

data "proxmox_virtual_environment_pool" "site_b_platform" {
  provider = proxmox.site_b_platform
  pool_id  = "cloud-ref-platform"
}

output "site_b_pools" {
  description = "Pools each Site B token can read."
  value = {
    tenant   = data.proxmox_virtual_environment_pool.site_b_tenant.pool_id
    platform = data.proxmox_virtual_environment_pool.site_b_platform.pool_id
  }
}
