# Changelog

All notable changes to this module are documented in this file. Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versioning follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.4.3] - 2026-05-22

### Fixed

- **Auto-AvSet broken for multi-RG VM stacks.** v1.4.0–v1.4.2 created exactly ONE `azurerm_availability_set.auto[0]` per zoneless region, placed in the first sorted RG from `var.vm_resource_groups`. Azure forbids cross-RG AvSet membership (a VM in RG-A cannot join an AvSet in RG-B), so VMs in any other RG failed at apply time with `BadRequest: Entity resourceGroupName in resource reference id ... is invalid`. Hit BBSWE security workload UKW where `sec_tenable_02` (tenable RG) couldn't join the AvSet placed in syslog RG.
- **Fix**: create one AvSet PER ResourceGroup containing enabled VMs. Multi-RG names are suffixed with an md5-hash of the RG name (`avset-<workload>-<env>-<region>-<hash>-001`) for uniqueness; single-RG stacks keep the clean `-001` form unchanged. Each VM looks up its RG's AvSet via the new `_vm_rg_name_per_vm` local. Per-VM `availability_set_resource_id` override still wins.

### Compatibility

- Bug-fix release. Single-RG stacks see no naming change. Multi-RG stacks (any zoneless region with VMs across more than one RG) get correct AvSet placement on next apply. v1.4.0–v1.4.2 consumers MUST bump to v1.4.3 if their stack has multi-RG VMs in a zoneless region.

## [1.4.2] - 2026-05-22

### Fixed

- **`effective_avset_id_per_vm` `coalesce` failure** for zoned-region VMs that have no per-VM `availability_set_resource_id`. v1.4.1 fixed the same class of bug in `_auto_avset_resource_group_name` but missed this second `coalesce(try(...), local._auto_avset_resource_id)` — when both branches are null (zoned region, no per-VM override), coalesce fails.
- **Fix**: replace `coalesce` with a conditional expression — `try(vm.availability_set_resource_id, null) != null ? vm.availability_set_resource_id : local._auto_avset_resource_id`. Null is a valid resolved value (zoned-region VMs use `zone` not AvSet) so we must permit it.

### Compatibility

- Bug-fix release. No new variables, no API changes. v1.4.0 and v1.4.1 consumers MUST bump to v1.4.2 — both earlier versions error at plan in any zoned region.

## [1.4.1] - 2026-05-22

### Fixed

- **`_auto_avset_resource_group_name` `coalesce` failure** when one branch resolved to null. v1.4.0 wrapped both fallback expressions in `try(...)` and combined with `coalesce` — but `coalesce` rejects null arguments, so if both `try()` calls returned null the whole expression errored: `Call to function "coalesce" failed: no non-null, non-empty-string arguments.` Hit in any zoned-region call where `_auto_avset_enabled = false` but the local still evaluates.
- **Fix**: gate the entire RG-name expression on `_auto_avset_enabled`, returning null when AvSet won't deploy. Inside the enabled branch, use `try()` (which permits null fallback) instead of `coalesce`. Simplified the two fallback expressions for readability: priority 1 reads from `local.rg_name_by_key`; priority 2 reads explicit `resource_group_name` from any VM; final fallback is null (relies on validator: if AvSet must deploy, at least one VM needs a usable RG reference).

### Compatibility

- Bug-fix release. No new variables, no API changes. Bump pin `v1.4.0` → `v1.4.1`.

## [1.4.0] - 2026-05-22

### Added

- **Auto-create Availability Set for zoneless regions.** When the stack's `var.location` has no Availability Zones (detected via `region_meta.zones` being empty — e.g. `ukwest`, `germanynorth`) AND the new `var.auto_create_availability_set = true` (default), the module creates one `azurerm_availability_set` per stack and joins every VM to it. Per-VM override via `vm.availability_set_resource_id` still wins.
- For zoned regions (e.g. `uksouth`), the module does NOT create an AvSet; VMs use their per-VM `zone` field as today (unchanged behaviour).
- Forces `zone = null` on every VM when an effective AvSet exists for that VM. AVM compute VM module rejects deployments where both `zone` and `availability_set_resource_id` are set.

### Added (variables)

- `auto_create_availability_set` — `bool`, default `true`. Set `false` to suppress auto-creation even for zoneless regions.
- `auto_availability_set_config` — `object({ name, platform_fault_domain_count, platform_update_domain_count, tags })`. Name defaults to `avset-<workload>-<environment>-<region_short>-001` (CAF). Fault domains default to 2, update domains to 5 (Azure max for non-zonal).

### Compatibility

- Non-breaking. Existing tfvars in zoned regions (e.g. UKS) behave identically — zone-based placement continues. Stacks in zoneless regions (e.g. UKW) get auto-AvSet placement on next apply; if the consumer has been managing AvSets out-of-band via per-VM `availability_set_resource_id`, those overrides continue to win.

## [1.3.3] and earlier

(History prior to CHANGELOG creation. Tags v1.0.0 through v1.3.3 exist on the repo.)
