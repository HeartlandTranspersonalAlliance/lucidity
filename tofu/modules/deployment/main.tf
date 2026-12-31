terraform {
  required_providers {
    aws        = { source = "hashicorp/aws", version = "~> 6.0" }
    cloudflare = { source = "cloudflare/cloudflare", version = "~> 5.22" }
  }
}

variable "stage" {
  type = string
  validation {
    condition     = contains(["foundation", "compute", "edge", "quarantine"], var.stage)
    error_message = "Select foundation, compute, edge or quarantine."
  }
}

variable "ami_id" {
  type = string
  validation {
    condition     = var.ami_id == "" || can(regex("^ami-[0-9a-f]{17}$", var.ami_id))
    error_message = "Record an exact regional AMI ID in the deployment contract."
  }
}

variable "dns" {
  type = map(string)
  validation {
    condition     = alltrue([for key, name in var.dns : can(regex("^[a-z0-9-]+[.]heartlandta[.]org$", name))]) && contains(keys(var.dns), "mesh") && length(distinct(values(var.dns))) == length(var.dns)
    error_message = "Use distinct, explicit heartlandta.org subdomains including mesh."
  }
}

variable "state_key" {
  type = string
  validation {
    condition     = var.state_key == "lucidity/production/nixos.tfstate"
    error_message = "Do not reuse the legacy stack's remote state."
  }
}
variable "state_bucket" { type = string }
variable "oidc_provider_arn" { type = string }
variable "cloudflare_zone_id" { type = string }

locals {
  name    = "lucidity-production-nixos"
  compute = var.stage != "foundation"
  edge    = var.stage == "edge"
  region  = "us-east-2"
  account = data.aws_caller_identity.current.account_id
  tags    = { Name = local.name }
}

data "aws_caller_identity" "current" {}

resource "aws_kms_key" "storage" {
  description             = "Lucidity production NixOS disks, backups and runtime secret metadata"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  lifecycle { prevent_destroy = true }
}

variable "runtime_secrets" {
  type    = set(string)
  default = []
  validation {
    condition     = alltrue([for name in var.runtime_secrets : can(regex("^lucidity/production/[a-z0-9-]+$", name))])
    error_message = "Runtime secrets must be named within the production namespace."
  }
}

resource "aws_secretsmanager_secret" "runtime" {
  for_each                = setunion(toset(["openpost", "matrix", "ooye", "cloudflare", "monitoring", "restic", "admin", "nebula"]), toset([for name in var.runtime_secrets : trimprefix(name, "lucidity/production/")]))
  name                    = "lucidity/production/${each.key}"
  recovery_window_in_days = 30
  kms_key_id              = aws_kms_key.storage.arn
  lifecycle { prevent_destroy = true }
}

module "restic" {
  source       = "../restic-bucket"
  project_name = "lucidity"
  environment  = "production"
  aws_region   = local.region
}

module "backup" {
  source             = "../node-backups"
  project_name       = "lucidity"
  environment        = "production-nixos"
  tags               = { Environment = "production" }
  kms_key_arn        = aws_kms_key.storage.arn
  instance_arns      = local.compute ? { lucidity = aws_instance.host[0].arn } : {}
  instance_role_arns = { lucidity = aws_iam_role.host.arn }
  retention_days     = 7
}

output "instance_id" { value = one(aws_instance.host[*].id) }
output "boot_ami" { value = one(aws_instance.host[*].ami) }
output "host_ip" { value = one(aws_eip.host[*].public_ip) }
output "data_volume_id" { value = one(aws_ebs_volume.data[*].id) }
output "backup_bucket" { value = module.restic.bucket_name }
output "release_bucket" { value = aws_s3_bucket.releases.bucket }
output "release_key_arn" { value = aws_kms_key.signing.arn }
output "github_infra_plan_role_arn" { value = aws_iam_role.github["plan"].arn }
output "github_infra_apply_role_arn" { value = aws_iam_role.github["apply"].arn }
output "github_release_role_arn" { value = aws_iam_role.github["release"].arn }
output "bootstrap_document" { value = one(aws_ssm_document.bootstrap[*].name) }
output "bootstrap_document_version" { value = one(aws_ssm_document.bootstrap[*].document_version) }
output "bootstrap_document_hash" { value = one(aws_ssm_document.bootstrap[*].hash) }
