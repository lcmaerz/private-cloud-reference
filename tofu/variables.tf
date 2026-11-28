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
