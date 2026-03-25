# terraform-azurerm-scc-workload-vm

Azure workload VM deployment module using AVM. Handles encryption-at-host feature registration, tagging, diagnostics, and optional ASR/BCDR replication.

## Usage

```hcl
module "workload_vms" {
  source = "git::https://github.com/TysonTech-net/terraform-azurerm-scc-workload-vm.git?ref=v1.0.0"

  subscription_id = var.subscription
  workload        = var.naming.workload
  environment     = var.naming.env
  location        = "uksouth"
  tags            = var.tags
  vms             = var.vms
}
```

## Features

- AVM-based VM deployment with full customisation
- Auto-registers EncryptionAtHost feature via azapi
- Region metadata lookup for naming and tagging
- Optional ASR/BCDR replication via [scc-bcdr-vm-replication](https://github.com/TysonTech-net/terraform-azurerm-scc-bcdr-vm-replication)

## Requirements

| Name | Version |
|------|---------|
| terraform | ~> 1.12 |
| azurerm | ~> 4.0 |
| azapi | ~> 2.0 |
