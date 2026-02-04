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
