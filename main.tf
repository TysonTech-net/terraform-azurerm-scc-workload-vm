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

module "region_metadata" {
  source    = "../common-region-metadata"
  location  = var.location
  overrides = var.region_metadata_overrides
}

locals {
  region_meta         = module.region_metadata.metadata
  tag_filter_enabled  = length(var.tag_keys_to_include) > 0
  normalized_tag_keys = [for k in var.tag_keys_to_include : lower(k)]
  filtered_input_tags = local.tag_filter_enabled ? {
    for k, v in var.tags : k => v if contains(local.normalized_tag_keys, lower(k))
  } : var.tags

  baseline_tags = {
    environment         = lower(var.environment)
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

  module_tags = merge(local.filtered_input_tags, local.sanitized_baseline_tags)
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

# Optional DR resource groups for ASR targets
module "avm_res_compute_virtualmachine" {
  source  = "Azure/avm-res-compute-virtualmachine/azurerm"
  version = "0.19.3"

  for_each = var.vms

  # Ensure any requested per-VM resource groups are created first
  depends_on = [module.vm_resource_groups]

  # Required
  name     = each.value.name
  location = coalesce(try(each.value.location, null), var.location)
  resource_group_name = coalesce(
    try(local.rg_name_by_key[try(each.value.resource_group_key, "__none__")], null),
    try(each.value.resource_group_name, null)
  )
  zone = try(each.value.zone, null)
  # Auto-inject NIC diagnostics when LAW is provided and NIC has none defined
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
  account_credentials          = try(each.value.account_credentials, null)
  additional_unattend_contents = try(each.value.additional_unattend_contents, null)
  admin_password               = try(each.value.admin_password, null)
  admin_ssh_keys = coalesce(
    try(each.value.account_credentials.admin_credentials.ssh_keys, null),
    try(each.value.admin_ssh_keys, []),
    []
  )
  admin_username = coalesce(
    try(each.value.account_credentials.admin_credentials.username, null),
    try(each.value.admin_username, null)
  )
  generate_admin_password_or_ssh_key = try(each.value.account_credentials.admin_credentials.generate_admin_password_or_ssh_key, null)
  allow_extension_operations         = try(each.value.allow_extension_operations, null)
  availability_set_resource_id       = try(each.value.availability_set_resource_id, null)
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
  enable_telemetry                                       = try(each.value.enable_telemetry, null)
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
