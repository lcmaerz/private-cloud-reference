# One provider per token (INV-02): each tenant's resources can only ever be created with
# that tenant's token, edge gateways and the probe only with the platform token. HTTPS API over
# wg-oob only; there is deliberately no ssh block, so no resource can fall back to host SSH.
#
# insecure = true: PVE serves its self-signed node certificate and the provider has no CA
# pin option. The path is wg-oob (WireGuard-authenticated to the operator's key), so a MITM
# needs the tunnel first. Replace with a trusted certificate once step-ca issues one.

provider "proxmox" {
  alias     = "site_a_tenant"
  endpoint  = "https://10.90.253.1:8006/"
  api_token = var.site_a_tenant_token
  insecure  = true
}

provider "proxmox" {
  alias     = "site_a_tenant_b"
  endpoint  = "https://10.90.253.1:8006/"
  api_token = var.site_a_tenant_b_token
  insecure  = true
}

provider "proxmox" {
  alias     = "site_a_platform"
  endpoint  = "https://10.90.253.1:8006/"
  api_token = var.site_a_platform_token
  insecure  = true
}

provider "proxmox" {
  alias     = "site_b_tenant"
  endpoint  = "https://10.90.253.2:8006/"
  api_token = var.site_b_tenant_token
  insecure  = true
}

provider "proxmox" {
  alias     = "site_b_platform"
  endpoint  = "https://10.90.253.2:8006/"
  api_token = var.site_b_platform_token
  insecure  = true
}
