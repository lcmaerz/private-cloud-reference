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
  description = "tofu-tenant@pve!cloud-ref=<secret> for Site A (tenant A)."
  type        = string
  sensitive   = true
}

variable "site_a_tenant_b_token" {
  description = "tofu-tenant-b@pve!cloud-ref=<secret> for Site A (tenant B)."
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

variable "site_a_wg0_port" {
  description = "UDP port of edge-gw-a's wg0, listen and public (it has its own public IPv4). From .env SITE_A_WG0_PORT; default 51820 (ASM-02)."
  type        = number
  default     = 51820

  validation {
    condition     = var.site_a_wg0_port >= 1 && var.site_a_wg0_port <= 65535
    error_message = "site_a_wg0_port must be 1-65535."
  }
}

variable "site_a_edge_wan_mac" {
  description = "MAC of edge-gw-a's WAN NIC, pinned so a rebuild (V-07) keeps it (SITE_A_EDGE_WAN_MAC in .env)."
  type        = string

  validation {
    condition     = can(regex("^([0-9A-F]{2}:){5}[0-9A-F]{2}$", var.site_a_edge_wan_mac))
    error_message = "site_a_edge_wan_mac must be an upper-case MAC (AA:BB:CC:DD:EE:FF)."
  }
}

variable "site_a_ingress_open" {
  description = "Admit tcp/443 from the internet on edge-gw-a's WAN NIC (dmz-ingress; SITE_A_INGRESS_OPEN in .env)."
  type        = bool
  default     = false
}

variable "site_b_ingress_open" {
  description = "Admit tcp/443 (forwarded by the router) on edge-gw-b's WAN NIC (dmz-ingress-site-b; SITE_B_INGRESS_OPEN in .env)."
  type        = bool
  default     = false
}

variable "edge_day0_ssh" {
  description = "Temporary Day-0 SSH to edge-gw-a's WAN from operator_public_ip. Off by default: any plan without it closes the path again."
  type        = bool
  default     = false
}

# --- Site B ------------------------------------------------------------------------------

variable "site_b_tenant_token" {
  description = "tofu-tenant@pve!cloud-ref=<secret> for Site B."
  type        = string
  sensitive   = true
}

variable "site_b_platform_token" {
  description = "tofu-platform@pve!cloud-ref=<secret> for Site B."
  type        = string
  sensitive   = true
}

variable "site_b_node" {
  description = "PVE node name of the Site B host (from .env, not in Git: NG-04)."
  type        = string
}

variable "site_b_vm_storage" {
  description = "Storage for VM disks on Site B (from .env, not in Git: NG-04)."
  type        = string
}

variable "site_b_edge_wan_address" {
  description = "edge-gw-b WAN address on vmbr0, CIDR. Site B sits behind the operator's router, so this is a LAN address; udp/<site_b_wg0_port> is forwarded to it (from .env)."
  type        = string

  validation {
    condition     = can(cidrhost(var.site_b_edge_wan_address, 0)) && strcontains(var.site_b_edge_wan_address, "/")
    error_message = "site_b_edge_wan_address must be an IPv4 address with prefix, e.g. 192.0.2.10/24."
  }
}

variable "site_b_edge_wan_gateway" {
  description = "Default gateway for edge-gw-b's WAN, the router on the Site B LAN (from .env)."
  type        = string
}

variable "site_b_public_ip" {
  description = "Site B's public IPv4 (the router's), where udp/<site_b_wg0_port> reaches edge-gw-b (from .env, SITE_B_WG_ENDPOINT's address)."
  type        = string

  validation {
    condition     = can(regex("^\\d+\\.\\d+\\.\\d+\\.\\d+$", var.site_b_public_ip))
    error_message = "site_b_public_ip must be a single IPv4 address."
  }
}

variable "site_b_wg0_port" {
  description = "UDP port of edge-gw-b's wg0: its listen port and the public port the Site B router forwards to it, kept equal. From .env SITE_B_WG0_PORT; default 51820. Site B shares one public IPv4, so pick a port nothing else on the router uses."
  type        = number
  default     = 51820

  validation {
    condition     = var.site_b_wg0_port >= 1 && var.site_b_wg0_port <= 65535
    error_message = "site_b_wg0_port must be 1-65535."
  }
}

variable "operator_lan_ip" {
  description = "The workstation's address on the Site B LAN: the only source allowed on edge-gw-b's Day-0 SSH path (from .env)."
  type        = string
  default     = ""
}

variable "edge_b_day0_ssh" {
  description = "Temporary Day-0 SSH to edge-gw-b's WAN from operator_lan_ip. Off by default: any plan without it closes the path again."
  type        = bool
  default     = false
}

variable "ntfy_public_ip" {
  description = "Public IPv4 of the self-hosted ntfy box (ntfy-selfhost; from .env NTFY_PUBLIC_IP, not in Git: NG-04). obs-core-b's only paging destination."
  type        = string
  validation {
    condition     = can(regex("^[0-9]{1,3}(\\.[0-9]{1,3}){3}$", var.ntfy_public_ip))
    error_message = "ntfy_public_ip must be an IPv4 address (NTFY_PUBLIC_IP in .env)."
  }
}
