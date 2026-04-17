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

variable "asr_config" {
  description = <<DESC
Region-level ASR configuration for VM replication using Azure Site Recovery.
When provided and at least one VM has asr.enabled = true, the BCDR replication
module is instantiated to replicate VMs to the target region.

Required fields:
  - target_location: Target Azure region for replication (e.g., "ukwest")

Infrastructure toggle:
  - infrastructure_enabled: Master toggle for ASR infrastructure (fabrics, containers,
    storage account, replication policy). Set to false to disable all ASR resources
    without removing the asr_config block. Defaults to true.

Vault configuration (one of):
  - use_existing_vault = true with vault_name and vault_resource_group_name
  - use_existing_vault = false to create a new vault

Target defaults (can be overridden per-VM via asr block):
  - target_network_id, target_subnet_name: Default network for failover
  - target_resource_group_id/key: Default RG for replicated disks
DESC

  type = object({
    target_location = string

    # Master toggle for ASR infrastructure (fabrics, containers, etc.)
    infrastructure_enabled = optional(bool, true)

    # Recovery Services Vault
    use_existing_vault        = optional(bool, false)
    vault_name                = optional(string)
    vault_resource_group_name = optional(string)
    vault_resource_group_key  = optional(string)

    # Replication Policy
    recovery_point_retention_in_minutes          = optional(number, 1440) # 24 hours
    app_consistent_snapshot_frequency_in_minutes = optional(number, 240)  # 4 hours

    # Target Network (defaults for all VMs)
    target_network_id             = optional(string)
    target_network_name           = optional(string)
    target_network_resource_group = optional(string)
    target_subnet_name            = optional(string)

    # Target Resource Group (defaults for all VMs)
    target_resource_group_id   = optional(string)
    target_resource_group_name = optional(string)
    target_resource_group_key  = optional(string)

    # Capacity Reservation (optional)
    enable_capacity_reservation = optional(bool, false)
    capacity_reservation_sku    = optional(string)

    # Test Failover Network (optional)
    # When enabled, creates an isolated VNet in the target region with subnets
    # matching the target subnet names. Used for DR drills without impacting
    # production. No peering, no DNS, no routes.
    #
    # Address space must be provided explicitly. Subnets are auto-divided
    # as /28 blocks within the VNet address space (one per distinct
    # target_subnet_name referenced by ASR-enabled VMs).
    create_test_network = optional(bool, false)
    # VNet address space for the test failover network. Must be large enough
    # to fit one /28 per target subnet. Example: ["10.101.6.0/24"]
    test_network_address_space = optional(list(string), [])
    # Subnet prefix length for auto-divided test subnets. Default /28 (16 IPs)
    # is sufficient for DR drill VMs. Increase if more IPs needed per subnet.
    test_network_subnet_newbits = optional(number, 4)

    # Automation Account for ASR agent auto-update (optional)
    # Resource ID of an Automation Account whose managed identity will run
    # runbooks to update the Mobility Service agent on replicated VMs.
    # Can be cross-subscription (e.g. central management subscription).
    # When null, auto-update is disabled and agents stay on installed version.
    automation_account_id = optional(string)
  })
  default = null
}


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
