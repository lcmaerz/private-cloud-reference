# Supplied by ./run.sh from .env (site names) and the Keychain (secrets).

variable "state_passphrase" {
  description = "State/plan encryption passphrase (Keychain: cloud-ref-tofu / state-passphrase)."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.state_passphrase) >= 32
    error_message = "The state passphrase must be at least 32 characters."
  }
}

variable "site_a_tenant_token" {
  description = "tofu-tenant@pve!cloud-ref=<secret> for Site A."
  type        = string
  sensitive   = true
}

variable "site_a_platform_token" {
  description = "tofu-platform@pve!cloud-ref=<secret> for Site A."
  type        = string
  sensitive   = true
}

variable "site_a_node" {
  description = "PVE node name of the Site A host (from .env, not in Git: NG-04)."
  type        = string
}

variable "site_a_vm_storage" {
  description = "Storage for VM disks on Site A (from .env, not in Git: NG-04)."
  type        = string
}

variable "site_a_edge_wan_address" {
  description = "edge-gw-a WAN address on vmbr0, CIDR (bridged public IPv4; from .env)."
  type        = string

  validation {
    condition     = can(cidrhost(var.site_a_edge_wan_address, 0)) && strcontains(var.site_a_edge_wan_address, "/")
    error_message = "site_a_edge_wan_address must be an IPv4 address with prefix, e.g. 192.0.2.10/24."
  }
}

variable "site_a_edge_wan_gateway" {
  description = "Default gateway for edge-gw-a's WAN (from .env)."
  type        = string
}

variable "operator_public_ip" {
  description = "The operator's static public IPv4, the only source allowed on the Day-0 SSH path (from .env)."
  type        = string

  validation {
    condition     = can(regex("^\\d+\\.\\d+\\.\\d+\\.\\d+$", var.operator_public_ip))
    error_message = "operator_public_ip must be a single IPv4 address."
  }
}

variable "edge_day0_ssh" {
  description = "Temporary Day-0 SSH to edge-gw-a's WAN from operator_public_ip. Off by default: any plan without it closes the path again."
  type        = bool
  default     = false
}
