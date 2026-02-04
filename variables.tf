###############################################
# Variables for Virtual Machine stack
###############################################

variable "subscription_id" {
  description = "Subscription ID for provider context (not used directly)."
  type        = string
}

variable "customer_prefix" {
  description = "Optional customer prefix to include in names via calling conventions."
  type        = string
  default     = ""
}

variable "workload" {
  description = "Workload identifier (e.g., apps, platform)."
  type        = string
}

variable "environment" {
  description = "Environment name (e.g., prod, dev)."
  type        = string
}

variable "location" {
  description = "Default Azure region to use when a VM item doesn't specify one."
  type        = string
}

variable "tags" {
  description = "Tags to apply to resources (merged with per‑VM tags when provided)."
  type        = map(string)
  default     = {}
}

variable "log_analytics_workspace_id" {
  description = "Optional LAW resource ID for diagnostics. When set and per‑VM diagnostics are not provided, a default diagnostics block is attached to the VM."
  type        = string
  default     = null
}

variable "vm_resource_groups" {
  description = "Optional map of Resource Groups to create for VMs. Keys are friendly references usable from vms[*].resource_group_key."
  type = map(object({
    name     = optional(string)
    location = optional(string)
    tags     = optional(map(string))
  }))
  default = {}
}

variable "enable_automatic_updates_default" {
  description = "Default value applied to enable_automatic_updates when a VM item omits the flag."
  type        = bool
  default     = true
}

variable "patch_mode_default" {
  description = "Optional default patch_mode applied when a VM item omits the setting."
  type        = string
  default     = null
}

variable "secure_boot_enabled_default" {
  description = "Default value applied to secure_boot_enabled when a VM item omits the flag."
  type        = bool
  default     = true
}

variable "vtpm_enabled_default" {
  description = "Default value applied to vtpm_enabled when a VM item omits the flag."
  type        = bool
  default     = true
}

variable "tag_keys_to_include" {
  description = "Subset of tag keys from `tags` to propagate to VM resources. Empty list keeps all provided tags."
  type        = list(string)
  default     = ["owner", "service", "cost_centre", "application"]
}

variable "region_metadata_overrides" {
  description = "Optional overrides for region metadata keyed by normalized region name (lowercase without spaces)."
  type = map(object({
    display_name    = optional(string)
    short_name      = optional(string)
    paired_region   = optional(string)
    geography       = optional(string)
    geography_group = optional(string)
    zones           = optional(list(string))
  }))
  default = {}
}

variable "vms" {
  description = <<DESC
Map of VM definitions keyed by a friendly identifier.

Each VM must, at minimum, provide a `name` and a `network_interfaces` map. All other
properties are optional and either map directly onto the upstream AVM virtual machine
module or are used by this wrapper to stitch in management functionality (backup,
diagnostics, ASR, etc.).

The schema intentionally mirrors the set of attributes consumed in `main.tf`. New
properties can be introduced safely by using the catch-all `extra` or nested
`extra` attributes where provided.
DESC

  type    = any
  default = {}
}

# Optional: DR resource groups for ASR target placement


###############################################
# Optional: Azure Site Recovery (ASR) replication
###############################################



# Native ASR replication wiring coming from the management ASR module


# Default backup configuration to apply to all VMs (primary region only).
variable "backup_defaults" {
  description = "Default backup configuration for all VMs in this stack. Provide the Recovery Services Vault resource ID and the Backup Policy resource ID. Leave null in DR stacks."
  type = object({
    recovery_vault_resource_id = string
    backup_policy_resource_id  = string
  })
  default = null
}

variable "manage_backup_protected_items" {
  description = "When true, the module creates backup protected items itself using azapi, and suppresses AVM's built-in backup intent to avoid conflicts. Useful where AVM naming mismatches occur."
  type        = bool
  default     = false
}
