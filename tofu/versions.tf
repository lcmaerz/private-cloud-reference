# OpenTofu substrate for RFC-001 (INV-03): guest VMs, network attachment, encrypted state.
# Run through ./run.sh, which supplies tokens, the state passphrase and site names from
# .env and the macOS Keychain (nothing secret or site-specific lives in these files).

terraform {
  required_version = ">= 1.10.0"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "0.124.0"
    }
  }

  # State and plan are ciphertext at rest (V-06). enforced = true refuses to read or write
  # anything unencrypted, so a missing passphrase fails closed instead of writing plaintext.
  encryption {
    key_provider "pbkdf2" "passphrase" {
      passphrase = var.state_passphrase
    }
    method "aes_gcm" "state" {
      keys = key_provider.pbkdf2.passphrase
    }
    state {
      method   = method.aes_gcm.state
      enforced = true
    }
    plan {
      method   = method.aes_gcm.state
      enforced = true
    }
  }
}
