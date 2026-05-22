###############################################
# Resource Provider Feature Registration
###############################################

# Get current subscription for feature registration
data "azurerm_subscription" "current" {}

# Auto-register the EncryptionAtHost preview feature for Microsoft.Compute
# This is required before VMs can use encryption_at_host_enabled = true
# Uses azapi since azurerm auto-registers Microsoft.Compute provider
resource "azapi_resource_action" "encryption_at_host_feature" {
  type        = "Microsoft.Features/featureProviders/subscriptionFeatureRegistrations@2021-07-01"
  resource_id = "${data.azurerm_subscription.current.id}/providers/Microsoft.Features/featureProviders/Microsoft.Compute/subscriptionFeatureRegistrations/EncryptionAtHost"
  method      = "PUT"
  body        = {}

  lifecycle {
    ignore_changes = [body, resource_id]
  }
}

###############################################
# Virtual Machines (AVM)
###############################################

locals {
  # Minimal default diagnostic settings for VM resource when LAW is provided
  vm_diag_default = (
    var.log_analytics_workspace_id != null && trimspace(var.log_analytics_workspace_id) != ""
    ) ? {
    vm_diags = {
      name                  = "diag-vm"
      workspace_resource_id = var.log_analytics_workspace_id
      log_categories        = []
      log_groups            = []
      metric_categories     = ["AllMetrics"]
    }
  } : {}
}

locals {
  # Region metadata (inlined from common-region-metadata)
  _region_key = lower(replace(var.location, " ", ""))

  _base_metadata = {
    name            = lower(var.location)
    display_name    = var.location
    short_name      = local._region_key
    paired_region   = null
    geography       = null
    geography_group = null
    zones           = []
  }

  _static_metadata = {
    uksouth = {
      display_name    = "UK South"
      short_name      = "uks"
      paired_region   = "ukwest"
      geography       = "United Kingdom"
      geography_group = "EMEA"
      zones           = ["1", "2", "3"]
    }
    ukwest = {
      display_name    = "UK West"
      short_name      = "ukw"
      paired_region   = "uksouth"
      geography       = "United Kingdom"
      geography_group = "EMEA"
      zones           = []
    }
  }

  _override_metadata = try(var.region_metadata_overrides[local._region_key], {})

  region_meta = merge(
    local._base_metadata,
    try(local._static_metadata[local._region_key], {}),
    local._override_metadata,
  )
}

locals {
  tag_filter_enabled  = length(var.tag_keys_to_include) > 0
  normalized_tag_keys = [for k in var.tag_keys_to_include : lower(k)]
  filtered_input_tags = local.tag_filter_enabled ? {
    for k, v in var.tags : k => v if contains(local.normalized_tag_keys, lower(k))
  } : var.tags

  # Baseline tags for additional metadata (not for mandatory policy tags)
  # Note: Environment, Owner, CostCenter, deployed_by, source come from input tags
  baseline_tags = {
    workload            = lower(var.workload)
    region              = lower(var.location)
    region_display_name = try(local.region_meta.display_name, var.location)
    region_short_name   = try(local.region_meta.short_name, lower(var.location))
    paired_region       = try(local.region_meta.paired_region, null)
    managed_by          = "terraform"
    tf_stack            = "workload-vm"
  }

  sanitized_baseline_tags = {
    for k, v in local.baseline_tags :
    k => v
    if v != null && (!can(trimspace(v)) || trimspace(v) != "")
  }

  # Merge baseline tags first, then input tags so user-provided tags take precedence
  module_tags = merge(local.sanitized_baseline_tags, local.filtered_input_tags)
}

locals {
  name_prefix = trimspace(var.customer_prefix) != "" ? "${lower(var.customer_prefix)}-" : ""

  vm_resource_group_keys = keys(var.vm_resource_groups)
  vm_resource_group_suffixes = {
    for key in local.vm_resource_group_keys :
    key => (
      (
        trim(
          replace(
            replace(
              replace(lower(key), " ", "-"),
              "_", "-"
            ),
            "--", "-"
          ),
          "-"
        )
      ) != "" ?
      trim(
        replace(
          replace(
            replace(lower(key), " ", "-"),
            "_", "-"
          ),
          "--", "-"
        ),
        "-"
      ) :
      format("vmrg%02d", index(local.vm_resource_group_keys, key) + 1)
    )
  }

  vm_resource_groups_effective = {
    for key, rg in var.vm_resource_groups :
    key => merge(rg, {
      name = (
        try(trimspace(rg.name), "") != ""
        ) ? try(trimspace(rg.name), "") : format(
        "%srg-%s-%s-%s-%s-001",
        local.name_prefix,
        lower(var.workload),
        lower(var.environment),
        lower(var.location),
        local.vm_resource_group_suffixes[key]
      )
    })
  }
}

module "vm_resource_groups" {
  source  = "Azure/avm-res-resources-resourcegroup/azurerm"
  version = "0.2.1"

  for_each = local.vm_resource_groups_effective

  name             = each.value.name
  location         = coalesce(try(each.value.location, null), var.location)
  tags             = merge(local.module_tags, try(each.value.tags, {}))
  enable_telemetry = true
}

locals {
  rg_name_by_key = { for k, m in module.vm_resource_groups : k => m.resource.name }
}

###############################################################################
# Auto Availability Set for zoneless regions
###############################################################################
# When the stack's location has no Availability Zones available (e.g. UK West)
# AND var.auto_create_availability_set = true (default), the module creates ONE
# AvSet PER ResourceGroup containing enabled VMs. Azure forbids cross-RG AvSet
# membership — a VM in RG-A cannot join an AvSet in RG-B — so a single shared
# AvSet only works when all VMs share a single RG. Per-RG AvSets handle the
# multi-RG case (e.g. BBSWE security with separate tenable + syslog RGs).
#
# Per-VM override via vm.availability_set_resource_id still wins.
locals {
  _region_zoneless     = length(try(local.region_meta.zones, [])) == 0
  _auto_avset_enabled  = var.auto_create_availability_set && local._region_zoneless && length(var.vms) > 0
  _auto_avset_basename = coalesce(var.auto_availability_set_config.name, "avset-${lower(var.workload)}-${lower(var.environment)}-${try(local.region_meta.short_name, lower(var.location))}")

  # Per-VM resolved RG name. Mirrors AVM compute VM module's resource_group_name
  # resolution logic (line 194-197): RG key → rg_name_by_key lookup wins, else
  # explicit resource_group_name. Returns null if neither is set.
  _vm_rg_name_per_vm = {
    for vm_key, vm in var.vms : vm_key => coalesce(
      try(local.rg_name_by_key[vm.resource_group_key], null),
      try(vm.resource_group_name, null)
    )
    if try(vm.resource_group_key, null) != null || try(vm.resource_group_name, null) != null
  }

  # Distinct RG names containing enabled VMs (excluding VMs with an explicit
  # per-VM AvSet override — they don't need module-created AvSets).
  _auto_avset_rg_names = local._auto_avset_enabled ? toset([
    for vm_key, rg_name in local._vm_rg_name_per_vm : rg_name
    if try(var.vms[vm_key].availability_set_resource_id, null) == null
  ]) : []

  # Suffix the AvSet name with the RG short-suffix so multi-RG deployments get
  # unique names. Single-RG deployments keep the clean -001 form.
  _auto_avset_names = {
    for rg_name in local._auto_avset_rg_names :
    rg_name => (
      length(local._auto_avset_rg_names) == 1
      ? "${local._auto_avset_basename}-001"
      : "${local._auto_avset_basename}-${substr(md5(rg_name), 0, 4)}-001"
    )
  }
}

resource "azurerm_availability_set" "auto" {
  for_each = local._auto_avset_names

  name                         = each.value
  resource_group_name          = each.key
  location                     = var.location
  platform_fault_domain_count  = var.auto_availability_set_config.platform_fault_domain_count
  platform_update_domain_count = var.auto_availability_set_config.platform_update_domain_count
  managed                      = true

  tags = merge(local.module_tags, var.auto_availability_set_config.tags)
}

locals {
  # Per-VM effective AvSet ID. Per-VM override wins; else the auto-created
  # AvSet in the VM's RG; else null. null is valid for zoned-region VMs that
  # use `zone` instead.
  effective_avset_id_per_vm = {
    for vm_key, vm in var.vms : vm_key => (
      try(vm.availability_set_resource_id, null) != null
      ? vm.availability_set_resource_id
      : try(azurerm_availability_set.auto[local._vm_rg_name_per_vm[vm_key]].id, null)
    )
  }
}

# Optional DR resource groups for ASR targets
module "avm_res_compute_virtualmachine" {
  source  = "Azure/avm-res-compute-virtualmachine/azurerm"
  version = "0.20.0"

  for_each = var.vms

  # Ensure resource provider feature and resource groups are created first
  depends_on = [
    azapi_resource_action.encryption_at_host_feature,
    module.vm_resource_groups
  ]

  # Required
  name     = each.value.name
  location = coalesce(try(each.value.location, null), var.location)
  resource_group_name = coalesce(
    try(local.rg_name_by_key[try(each.value.resource_group_key, "__none__")], null),
    try(each.value.resource_group_name, null)
  )
  # zone is now required - set to null for no zone preference.
  # AVM enforces mutual exclusion between zone and availability_set_resource_id;
  # when an effective AvSet exists for this VM (auto-created or per-VM override),
  # force zone = null to avoid the conflict.
  zone = try(local.effective_avset_id_per_vm[each.key], null) != null ? null : try(each.value.zone, null)

  # Auto-inject NIC diagnostics when LAW is provided and NIC has none defined
  # Updated for v0.20.0: subnet_id -> private_ip_subnet_resource_id
  network_interfaces = {
    for nic_key, nic in each.value.network_interfaces :
    nic_key => merge(
      nic,
      {
        name = coalesce(
          try(nic.name, null),
          format("nic-%s-%s", lower(each.value.name), nic_key)
        )
        ip_configurations = {
          for cfg_key, cfg in nic.ip_configurations :
          cfg_key => merge(
            cfg,
            {
              name = coalesce(
                try(cfg.name, null),
                format("ipconfig-%s-%s-%s", lower(each.value.name), nic_key, cfg_key)
              )
              # v0.20.0 uses private_ip_subnet_resource_id instead of subnet_id
              private_ip_subnet_resource_id = coalesce(
                try(cfg.private_ip_subnet_resource_id, null),
                try(cfg.subnet_id, null)
              )
            }
          )
        }
      },
      (
        var.log_analytics_workspace_id != null && trimspace(var.log_analytics_workspace_id) != "" &&
        !(contains(keys(nic), "diagnostic_settings") && nic.diagnostic_settings != null && length(nic.diagnostic_settings) > 0)
        ) ? {
        diagnostic_settings = {
          diag = {
            name                  = format("diag-nic-%s-%s", lower(each.value.name), nic_key)
            workspace_resource_id = var.log_analytics_workspace_id
            metric_categories     = ["AllMetrics"]
            log_categories        = []
            log_groups            = []
          }
        }
      } : {}
    )
  }

  # Common optional pass-throughs (safely try, else omit)
  os_type                  = try(each.value.os_type, null)
  sku_size                 = try(each.value.sku_size, null)
  source_image_reference   = try(each.value.source_image_reference, null)
  source_image_resource_id = try(each.value.source_image_resource_id, null)
  managed_identities       = try(each.value.managed_identities, null)
  os_disk                  = try(each.value.os_disk, null)

  # Verbose optional pass-throughs aligned with AVM module interface
  # v0.20.0: Use account_credentials as the primary auth config
  # Build account_credentials from individual fields if not provided
  account_credentials = try(each.value.account_credentials, null) != null ? each.value.account_credentials : {
    admin_credentials = {
      username                           = coalesce(try(each.value.admin_username, null), "azureadmin")
      password                           = try(each.value.admin_password, null)
      ssh_keys                           = try(each.value.admin_ssh_keys, [])
      generate_admin_password_or_ssh_key = coalesce(try(each.value.generate_admin_password_or_ssh_key, null), false)
    }
    # Windows: must be true. Linux: set false when password is provided, true otherwise.
    password_authentication_disabled = lower(try(each.value.os_type, "Windows")) == "linux" && try(each.value.admin_password, null) != null ? false : true
  }

  additional_unattend_contents = try(each.value.additional_unattend_contents, null)

  # Deprecated in v0.20.0 - kept for backwards compatibility
  admin_password = try(each.value.admin_password, null)
  admin_ssh_keys = coalesce(
    try(each.value.account_credentials.admin_credentials.ssh_keys, null),
    try(each.value.admin_ssh_keys, []),
    []
  )
  admin_username = coalesce(
    try(each.value.account_credentials.admin_credentials.username, null),
    try(each.value.admin_username, null)
  )
  generate_admin_password_or_ssh_key = try(
    each.value.account_credentials.admin_credentials.generate_admin_password_or_ssh_key,
    each.value.generate_admin_password_or_ssh_key,
    null
  )
  allow_extension_operations   = try(each.value.allow_extension_operations, null)
  availability_set_resource_id = try(local.effective_avset_id_per_vm[each.key], null)
  azure_backup_configurations = (var.manage_backup_protected_items ? {} : coalesce(
    try(each.value.azure_backup_configurations, null),
    (var.backup_defaults != null ? {
      primary = {
        recovery_vault_resource_id = var.backup_defaults.recovery_vault_resource_id
        backup_policy_resource_id  = var.backup_defaults.backup_policy_resource_id
      }
    } : {}),
    {}
  ))
  boot_diagnostics                                       = try(each.value.boot_diagnostics, null)
  boot_diagnostics_storage_account_uri                   = try(each.value.boot_diagnostics_storage_account_uri, null)
  bypass_platform_safety_checks_on_user_schedule_enabled = try(each.value.bypass_platform_safety_checks_on_user_schedule_enabled, null)
  capacity_reservation_group_resource_id                 = try(each.value.capacity_reservation_group_resource_id, null)
  computer_name                                          = try(each.value.computer_name, null)
  custom_data                                            = try(each.value.custom_data, null)
  data_disk_managed_disks                                = try(each.value.data_disk_managed_disks, null)
  dedicated_host_group_resource_id                       = try(each.value.dedicated_host_group_resource_id, null)
  dedicated_host_resource_id                             = try(each.value.dedicated_host_resource_id, null)
  disable_password_authentication                        = try(each.value.disable_password_authentication, null)
  disk_controller_type                                   = try(each.value.disk_controller_type, null)
  edge_zone                                              = try(each.value.edge_zone, null)
  enable_automatic_updates                               = try(each.value.enable_automatic_updates, var.enable_automatic_updates_default)
  enable_telemetry                                       = coalesce(try(each.value.enable_telemetry, null), true)
  encryption_at_host_enabled                             = coalesce(try(each.value.encryption_at_host_enabled, null), true)
  eviction_policy                                        = try(each.value.eviction_policy, null)
  extensions                                             = try(each.value.extensions, null)
  extensions_time_budget                                 = try(each.value.extensions_time_budget, null)
  gallery_applications                                   = try(each.value.gallery_applications, null)
  generated_secrets_key_vault_secret_config              = try(each.value.generated_secrets_key_vault_secret_config, null)
  hotpatching_enabled                                    = try(each.value.hotpatching_enabled, null)
  license_type                                           = try(each.value.license_type, null)
  lock                                                   = try(each.value.lock, null)
  maintenance_configuration_resource_ids                 = coalesce(try(each.value.maintenance_configuration_resource_ids, null), {})
  max_bid_price                                          = try(each.value.max_bid_price, null)
  patch_assessment_mode                                  = try(each.value.patch_assessment_mode, null)
  patch_mode                                             = try(each.value.patch_mode, var.patch_mode_default)
  plan                                                   = try(each.value.plan, null)
  platform_fault_domain                                  = try(each.value.platform_fault_domain, null)
  priority                                               = try(each.value.priority, null)
  provision_vm_agent                                     = try(each.value.provision_vm_agent, null)
  proximity_placement_group_resource_id                  = try(each.value.proximity_placement_group_resource_id, null)
  public_ip_configuration_details                        = try(each.value.public_ip_configuration_details, null)
  reboot_setting                                         = try(each.value.reboot_setting, null)
  role_assignments                                       = try(each.value.role_assignments, null)
  role_assignments_system_managed_identity               = try(each.value.role_assignments_system_managed_identity, null)
  run_commands                                           = coalesce(try(each.value.run_commands, null), {})
  run_commands_secrets                                   = coalesce(try(each.value.run_commands_secrets, null), {})
  secrets                                                = try(each.value.secrets, null)
  secure_boot_enabled = try(
    each.value.secure_boot_enabled,
    var.secure_boot_enabled_default,
    null
  )
  shutdown_schedules                    = coalesce(try(each.value.shutdown_schedules, null), {})
  termination_notification              = try(each.value.termination_notification, null)
  timeouts                              = try(each.value.timeouts, null)
  timezone                              = try(each.value.timezone, null)
  user_data                             = try(each.value.user_data, null)
  virtual_machine_scale_set_resource_id = try(each.value.virtual_machine_scale_set_resource_id, null)
  vm_additional_capabilities            = try(each.value.vm_additional_capabilities, null)
  vtpm_enabled = try(
    each.value.vtpm_enabled,
    var.vtpm_enabled_default,
    null
  )
  winrm_listeners = try(each.value.winrm_listeners, null)

  # Diagnostics: use per-VM if provided, else attach a default when LAW is supplied
  diagnostic_settings = try(each.value.diagnostic_settings, local.vm_diag_default)

  # Tags
  tags = merge(local.module_tags, try(each.value.tags, {}))
}

###############################################
# Optional: Azure Site Recovery (ASR) replication (per-VM toggle)
###############################################

locals {
  vm_primary_disk = {
    for k, _ in var.vms : k => {
      managed_disk_id = coalesce(
        try(nonsensitive(module.avm_res_compute_virtualmachine[k].resource).os_disk[0].managed_disk_id, null),
        try(nonsensitive(module.avm_res_compute_virtualmachine[k].resource).storage_os_disk[0].managed_disk_id, null),
        try(nonsensitive(module.avm_res_compute_virtualmachine[k].virtual_machine).os_disk[0].managed_disk_id, null),
        try(nonsensitive(module.avm_res_compute_virtualmachine[k].virtual_machine).storage_os_disk[0].managed_disk_id, null),
        try(module.avm_res_compute_virtualmachine[k].virtual_machine.storage_profile_os_disk.managed_disk_id, null),
        try(module.avm_res_compute_virtualmachine[k].resource.storage_profile_os_disk.managed_disk_id, null),
        try(module.avm_res_compute_virtualmachine[k].virtual_machine.storage_profile_os_disk.managed_disk[0].id, null),
        try(module.avm_res_compute_virtualmachine[k].resource.storage_profile_os_disk.managed_disk[0].id, null),
        try(module.avm_res_compute_virtualmachine[k].resource.storage_os_disk[0].id, null),
        try(module.avm_res_compute_virtualmachine[k].resource.os_disk[0].id, null),
        try(module.avm_res_compute_virtualmachine[k].virtual_machine.storage_os_disk[0].id, null),
        try(module.avm_res_compute_virtualmachine[k].virtual_machine.os_disk[0].id, null)
      )
      storage_account_type = coalesce(
        try(module.avm_res_compute_virtualmachine[k].resource.os_disk[0].storage_account_type, null),
        try(module.avm_res_compute_virtualmachine[k].resource.storage_os_disk[0].managed_disk_type, null),
        try(module.avm_res_compute_virtualmachine[k].virtual_machine.os_disk[0].storage_account_type, null),
        try(module.avm_res_compute_virtualmachine[k].virtual_machine.storage_os_disk[0].managed_disk_type, null),
        try(module.avm_res_compute_virtualmachine[k].virtual_machine.storage_profile_os_disk.managed_disk_type, null),
        try(module.avm_res_compute_virtualmachine[k].virtual_machine.storage_profile_os_disk.managed_disk[0].storage_account_type, null),
        try(module.avm_res_compute_virtualmachine[k].resource.storage_os_disk[0].storage_account_type, null),
        try(module.avm_res_compute_virtualmachine[k].resource.os_disk[0].storage_account_type, null)
      )
    }
  }
  vm_data_disks = {
    for vm_key, _ in var.vms : vm_key => {
      for disk_key, disk in try(module.avm_res_compute_virtualmachine[vm_key].data_disks, {}) : disk_key => {
        disk_id = coalesce(
          try(disk.id, null),
          try(disk.managed_disk_id, null)
        )
        storage_account_type = coalesce(
          try(disk.storage_account_type, null),
          try(disk.managed_disk_type, null)
        )
      }
    }
  }

  asr_replication_candidates = {
    for vm_key, vm in var.vms :
    vm_key => {
      name = try(vm.name, vm_key)
      source = {
        location = lower(coalesce(try(vm.location, null), var.location))
        resource_group_name = coalesce(
          try(local.rg_name_by_key[try(vm.resource_group_key, "__none__")], null),
          try(vm.resource_group_name, null),
          ""
        )
        vm_id              = try(module.avm_res_compute_virtualmachine[vm_key].resource_id, null)
        os_disk            = try(local.vm_primary_disk[vm_key], {})
        data_disks         = try(local.vm_data_disks[vm_key], {})
        network_interfaces = try(module.avm_res_compute_virtualmachine[vm_key].network_interfaces, {})
      }
      asr_config = merge(
        {
          enabled                   = try(vm.asr_enabled, false) || try(vm.asr.enabled, false)
          target_resource_group_key = try(vm.asr.target_resource_group_key, null)
          target_resource_group_id  = try(vm.asr.target_resource_group_id, null)
        },
        try(vm.asr, {}),
      )
    }
    if try(vm.asr_enabled, false) || try(vm.asr.enabled, false) || try(vm.asr, null) != null
  }
}

###############################################
# Azure Site Recovery BCDR Replication
###############################################

locals {
  # Filter VMs that have ASR enabled
  asr_enabled_vms = {
    for vm_key, vm in var.vms :
    vm_key => vm
    if try(vm.asr_enabled, false) || try(vm.asr.enabled, false)
  }

  # Master toggle for ASR infrastructure (defaults to true if asr_config exists)
  asr_infrastructure_enabled = try(var.asr_config.infrastructure_enabled, true)

  # Only enable BCDR module if:
  # 1. asr_config is provided
  # 2. infrastructure_enabled is true (master toggle)
  # 3. There are VMs to replicate
  enable_bcdr = var.asr_config != null && local.asr_infrastructure_enabled && length(local.asr_enabled_vms) > 0

  # Build replicated_vms map for BCDR module
  # Conditional on the collection (not wrapping the expression) so Terraform
  # can infer a consistent map type even when the result is empty.
  bcdr_replicated_vms = {
    for vm_key, vm in(local.enable_bcdr ? local.asr_enabled_vms : {}) :
    vm_key => {
      vm_id = module.avm_res_compute_virtualmachine[vm_key].resource_id

      # Target resource group (VM-level override or region default)
      # Construct ID from name if name is provided: /subscriptions/{sub}/resourceGroups/{name}
      target_resource_group_id = coalesce(
        try(vm.asr.target_resource_group_id, null),
        try(local.rg_name_by_key[vm.asr.target_resource_group_key], null) != null ? module.vm_resource_groups[vm.asr.target_resource_group_key].resource.id : null,
        try(var.asr_config.target_resource_group_id, null),
        try(var.asr_config.target_resource_group_name, null) != null ? "/subscriptions/${var.subscription_id}/resourceGroups/${var.asr_config.target_resource_group_name}" : null,
        try(var.asr_config.target_resource_group_key, null) != null ? module.vm_resource_groups[var.asr_config.target_resource_group_key].resource.id : null
      )

      # Network configuration - extract VNet ID from first NIC's subnet
      # Subnet ID format: /subscriptions/.../virtualNetworks/{vnet}/subnets/{subnet}
      # We need VNet ID: /subscriptions/.../virtualNetworks/{vnet}
      source_network_id = try(
        regex("(.*/virtualNetworks/[^/]+)", [
          for nic_key, nic in module.avm_res_compute_virtualmachine[vm_key].network_interfaces :
          try(nic.ip_configuration[0].subnet_id, "")
        ][0])[0],
        null
      )
      target_network_id = coalesce(
        try(vm.asr.target_network_id, null),
        try(var.asr_config.target_network_id, null),
        try(var.asr_config.target_network_name, null) != null && try(var.asr_config.target_network_resource_group, null) != null ? "/subscriptions/${var.subscription_id}/resourceGroups/${var.asr_config.target_network_resource_group}/providers/Microsoft.Network/virtualNetworks/${var.asr_config.target_network_name}" : null
      )

      # Target zone/availability
      target_zone                         = try(vm.asr.target_zone, null)
      target_availability_set_id          = try(vm.asr.target_availability_set_id, null)
      target_proximity_placement_group_id = try(vm.asr.target_proximity_placement_group_id, null)

      # Disk configuration - OS Disk and Data Disks
      managed_disks = concat(
        # OS Disk
        local.vm_primary_disk[vm_key].managed_disk_id != null ? [{
          disk_id = local.vm_primary_disk[vm_key].managed_disk_id
          disk_type = coalesce(
            try(vm.asr.target_disk_type, null),
            local.vm_primary_disk[vm_key].storage_account_type
          )
          replica_disk_type = coalesce(
            try(vm.asr.target_disk_type, null),
            local.vm_primary_disk[vm_key].storage_account_type
          )
          target_disk_encryption_set_id = try(vm.asr.target_disk_encryption_set_id, null)
        }] : [],
        # Data Disks
        [for disk_key, disk in local.vm_data_disks[vm_key] : {
          disk_id = disk.disk_id
          disk_type = coalesce(
            try(vm.asr.target_disk_type, null),
            disk.storage_account_type
          )
          replica_disk_type = coalesce(
            try(vm.asr.target_disk_type, null),
            disk.storage_account_type
          )
          target_disk_encryption_set_id = try(vm.asr.target_disk_encryption_set_id, null)
        } if disk.disk_id != null]
      )

      # Network interfaces for failover
      network_interfaces = [for nic_key, nic in module.avm_res_compute_virtualmachine[vm_key].network_interfaces : {
        network_interface_id = nic.id
        target_static_ip     = try(vm.asr.target_static_ip, null)
        target_subnet_name = coalesce(
          try(vm.asr.target_subnet_name, null),
          try(var.asr_config.target_subnet_name, null)
        )
        # Test failover NIC config — uses the same subnet name in the test VNet.
        # ASR resolves by name, so the test VNet must have matching subnet names.
        #
        # failover_test_static_ip must be within the TEST VNet's subnet range,
        # which typically differs from production (e.g. test 10.101.6.16/28 vs
        # prod 10.1.6.0/24). Defaulting to target_static_ip would only work if
        # the test VNet mirrored the production address space, which is not
        # the common case. ASR rejects out-of-range IPs with error 28051
        # ("Replica IP address '<ip>' couldn't be updated...").
        #
        # Default to null, which lets ASR auto-allocate from the test subnet.
        # Callers who need a deterministic test IP set vm.asr.failover_test_static_ip
        # explicitly to an address inside the test subnet.
        failover_test_subnet_name = local.create_test_network ? coalesce(
          try(vm.asr.target_subnet_name, null),
          try(var.asr_config.target_subnet_name, null)
        ) : null
        failover_test_static_ip = local.create_test_network ? try(vm.asr.failover_test_static_ip, null) : null
      }]

      # Test failover network — isolated VNet created by this module
      test_network_id = local.create_test_network ? azurerm_virtual_network.asr_test[0].id : null

      # Multi-VM group for consistent recovery
      multi_vm_group_name = try(vm.asr.multi_vm_group_name, null)
    }
  }
}

###############################################
# ASR Test Failover Network
###############################################
# Creates an isolated VNet in the target region mirroring the target VNet's
# subnet structure. Used for DR drills (test failover) without impacting
# production. No peering, no DNS, no routes — purely for validating that
# replicated VMs boot and are accessible.
#
# Address space is derived by offsetting the second octet of each target
# VNet/subnet CIDR. For example, with the default offset of 100:
#   Target:  10.1.6.0/24  →  Test: 10.101.6.0/24
#
# Subnet names are preserved so ASR can resolve failover_test_subnet_name
# to the correct subnet in the test VNet.
###############################################

locals {
  # Whether to create the test failover network
  create_test_network = local.enable_bcdr && try(var.asr_config.create_test_network, false)

  # Target RG for the test VNet (same as ASR target RG or vault RG)
  _test_vnet_resource_group = try(coalesce(
    try(var.asr_config.target_resource_group_name, null),
    try(var.asr_config.vault_resource_group_name, null)
  ), null)

  # Collect distinct target_subnet_name values from ASR-enabled VMs.
  # These are plan-time-known strings from the var.vms config, safe for for_each.
  _asr_target_subnet_names = local.create_test_network ? toset(distinct(compact([
    for vm_key, vm in local.asr_enabled_vms : coalesce(
      try(vm.asr.target_subnet_name, null),
      try(var.asr_config.target_subnet_name, null)
    )
  ]))) : toset([])

  # Sort subnet names for deterministic cidrsubnet index assignment
  _asr_target_subnet_names_sorted = sort(tolist(local._asr_target_subnet_names))

  # Auto-divide the test VNet address space into /28 subnets (one per target subnet)
  # Uses cidrsubnet() with a sequential index based on sorted subnet names.
  # Example with address_space ["10.101.6.0/24"] and newbits=4:
  #   subnet 0: 10.101.6.0/28
  #   subnet 1: 10.101.6.16/28
  _test_subnet_newbits = try(var.asr_config.test_network_subnet_newbits, 4)
  _test_subnets = {
    for idx, name in local._asr_target_subnet_names_sorted : name => [
      cidrsubnet(try(var.asr_config.test_network_address_space[0], "10.100.0.0/24"), local._test_subnet_newbits, idx)
    ]
  }
}

locals {
  # Target region short name for test VNet naming (e.g. "ukw" for ukwest)
  # Guarded: only evaluated when asr_config is provided
  _target_region_short = var.asr_config != null ? try(
    local._static_metadata[lower(replace(var.asr_config.target_location, " ", ""))].short_name,
    substr(lower(replace(var.asr_config.target_location, " ", "")), 0, 3)
  ) : ""
}

# Test failover VNet - isolated, no peering, no DNS, no routes
resource "azurerm_virtual_network" "asr_test" {
  count = local.create_test_network ? 1 : 0

  name                = "vnet-${var.workload}-${var.environment}-test-${local._target_region_short}-001"
  location            = var.asr_config.target_location
  resource_group_name = local._test_vnet_resource_group
  address_space       = var.asr_config.test_network_address_space
  tags                = merge(local.module_tags, { purpose = "asr-test-failover" })
}

# Blank NSG for test subnets - required by Azure Policy (subnets must have an NSG)
resource "azurerm_network_security_group" "asr_test" {
  count = local.create_test_network ? 1 : 0

  name                = "nsg-${var.workload}-${var.environment}-test-${local._target_region_short}-001"
  location            = var.asr_config.target_location
  resource_group_name = local._test_vnet_resource_group
  tags                = merge(local.module_tags, { purpose = "asr-test-failover" })
}

# One subnet per target_subnet_name, with matching names for ASR resolution.
# CIDRs don't need to match production since the test VNet is isolated.
# NSG association is separate (requires the subnet NSG Deny policy to be
# set to Audit in platform_shared).
resource "azurerm_subnet" "asr_test" {
  for_each = local.create_test_network ? local._test_subnets : {}

  name                 = each.key
  virtual_network_name = azurerm_virtual_network.asr_test[0].name
  resource_group_name  = local._test_vnet_resource_group
  address_prefixes     = each.value
}

resource "azurerm_subnet_network_security_group_association" "asr_test" {
  for_each = local.create_test_network ? local._test_subnets : {}

  subnet_id                 = azurerm_subnet.asr_test[each.key].id
  network_security_group_id = azurerm_network_security_group.asr_test[0].id
}

module "bcdr_replication" {
  count  = local.enable_bcdr ? 1 : 0
  source = "git::https://github.com/TysonTech-net/terraform-azurerm-scc-bcdr-vm-replication.git?ref=v1.1.2"

  depends_on = [
    module.avm_res_compute_virtualmachine,
    azurerm_subnet_network_security_group_association.asr_test,
  ]

  # Source and Target Locations
  source_location = var.location
  target_location = var.asr_config.target_location

  # Recovery Services Vault
  use_existing_vault = var.asr_config.use_existing_vault
  vault_name         = var.asr_config.vault_name
  vault_resource_group_name = coalesce(
    var.asr_config.vault_resource_group_name,
    try(local.rg_name_by_key[var.asr_config.vault_resource_group_key], null)
  )

  # Target Resource Group for ASR infrastructure (staging storage, fabrics, etc.)
  target_resource_group_name = coalesce(
    var.asr_config.target_resource_group_name,
    try(local.rg_name_by_key[var.asr_config.target_resource_group_key], null),
    var.asr_config.vault_resource_group_name
  )

  # Replication Policy
  recovery_point_retention_in_minutes                  = var.asr_config.recovery_point_retention_in_minutes
  application_consistent_snapshot_frequency_in_minutes = var.asr_config.app_consistent_snapshot_frequency_in_minutes

  # Replicated VMs
  replicated_vms = local.bcdr_replicated_vms

  # Capacity Reservation (optional)
  enable_capacity_reservation     = try(var.asr_config.enable_capacity_reservation, false)
  capacity_reservation_target_sku = try(var.asr_config.capacity_reservation_sku, "")

  # Automation Account for agent auto-update (optional, can be cross-subscription)
  automation_account_id = try(var.asr_config.automation_account_id, null)

  # Telemetry
  enable_telemetry = true

  # Tags
  tags = local.module_tags
}
