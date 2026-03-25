output "virtual_machine_ids" {
  description = "Map of VM resource IDs keyed by input key"
  value       = { for k, m in module.avm_res_compute_virtualmachine : k => m.resource_id }
}

output "virtual_machines" {
  description = "Full module outputs per VM (sensitive contains credentials)"
  value       = module.avm_res_compute_virtualmachine
  sensitive   = true
}

output "created_vm_resource_groups" {
  description = "Map of created VM resource group names keyed by vm_resource_groups map key"
  value       = { for k, m in module.vm_resource_groups : k => m.resource.name }
}

output "asr_replication_candidates" {
  description = "Map of ASR-eligible VM metadata for downstream ASR orchestration"
  value       = local.asr_replication_candidates
  sensitive   = true
}

###############################################
# BCDR Replication Outputs
###############################################

output "bcdr_enabled" {
  description = "Whether BCDR replication is enabled for this region"
  value       = local.enable_bcdr
}

output "bcdr_vault_name" {
  description = "Name of the Recovery Services Vault used for BCDR"
  value       = try(module.bcdr_replication[0].vault_name, null)
}

output "bcdr_replicated_vm_ids" {
  description = "Map of replicated VM resource IDs"
  value       = try({ for k, v in module.bcdr_replication[0].replicated_vms : k => v.id }, {})
}

output "bcdr_site_recovery_fabric_source" {
  description = "Source site recovery fabric name"
  value       = try(module.bcdr_replication[0].site_recovery_fabric_name_source, null)
}

output "bcdr_site_recovery_fabric_target" {
  description = "Target site recovery fabric name"
  value       = try(module.bcdr_replication[0].site_recovery_fabric_name_target, null)
}
