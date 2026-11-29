variable "node_name" {
  description = "PVE node the VM runs on."
  type        = string
}

variable "vm_id" {
  description = "VMID of the guest."
  type        = number
}

variable "addresses" {
  description = "Addresses the guest may use on net0 (ipfilter-net0). PVE adds the NIC's link-local IPv6 itself."
  type        = list(string)

  validation {
    condition     = length(var.addresses) > 0
    error_message = "ipfilter-net0 needs at least one address, or the guest has no network."
  }
}

variable "instance" {
  description = "Changes whenever the VM is recreated (e.g. its NIC MAC). PVE deletes <vmid>.fw with the VM, so the firewall must be recreated with it."
  type        = string
}

variable "rules" {
  description = "Rules in order (first match wins). Allow rules by default; action = \"DROP\" carves exceptions out of a permissive policy. Everything not matched follows the input/output policies."
  type = list(object({
    type    = string                     # in | out
    action  = optional(string, "ACCEPT") # ACCEPT | DROP
    proto   = optional(string)           # tcp | udp | icmp; null = any
    dport   = optional(string)
    source  = optional(string)
    dest    = optional(string)
    comment = string
  }))

  validation {
    condition     = alltrue([for r in var.rules : contains(["ACCEPT", "DROP"], r.action)])
    error_message = "rule action must be ACCEPT or DROP."
  }
}

variable "input_policy" {
  description = "Default for inbound traffic. DROP: REJECT degrades to DROP for guests on the nftables backend anyway."
  type        = string
  default     = "DROP"
}

variable "output_policy" {
  description = "Default for outbound traffic."
  type        = string
  default     = "DROP"
}
