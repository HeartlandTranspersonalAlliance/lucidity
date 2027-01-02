terraform {
  required_version = ">= 1.10.0, < 2.0.0"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "8.12.0"
    }
  }
}

variable "project_id" {
  type     = string
  nullable = false
  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,28}[a-z0-9]$", var.project_id))
    error_message = "Supply the approved Google Cloud project ID."
  }
}

variable "aws_account_id" {
  type     = string
  nullable = false
  validation {
    condition     = can(regex("^[0-9]{12}$", var.aws_account_id))
    error_message = "Supply the 12-digit AWS account ID."
  }
}

variable "aws_role_id" {
  type     = string
  nullable = false
  validation {
    condition     = can(regex("^AROA[A-Z0-9]{17}$", var.aws_role_id))
    error_message = "Supply the unique 21-character RoleId of lucidity-production-nixos-host."
  }
}

variable "aws_instance_id" {
  type     = string
  nullable = false
  validation {
    condition     = can(regex("^i-[0-9a-f]{17}$", var.aws_instance_id))
    error_message = "Supply the reviewed Lucidity EC2 instance ID from us-east-2."
  }
}

variable "enable_federation" {
  type     = bool
  nullable = false
  default  = false
}

locals {
  # See tofu/modules/deployment/{main,host,compute}.tf. EC2 uses the instance
  # ID as its session name. The immutable role ID also pins this role's lifetime.
  session_arn = "arn:aws:sts::${var.aws_account_id}:assumed-role/lucidity-production-nixos-host/${var.aws_instance_id}"
  condition = join(" && ", [
    "assertion.account == '${var.aws_account_id}'",
    "assertion.arn == '${local.session_arn}'",
    "assertion.userid == '${var.aws_role_id}:${var.aws_instance_id}'",
  ])
}

resource "google_project_service" "required" {
  for_each = toset([
    "admin.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "sts.googleapis.com",
  ])
  project            = var.project_id
  service            = each.value
  disable_on_destroy = false
}

resource "google_service_account" "reader" {
  project      = var.project_id
  account_id   = "lucidity-matrix-reader"
  display_name = "Lucidity Matrix group membership reader"
  depends_on   = [google_project_service.required]
}

resource "google_iam_workload_identity_pool" "reader" {
  project                   = var.project_id
  workload_identity_pool_id = "lucidity-matrix-reader"
  depends_on                = [google_project_service.required]
}

resource "google_iam_workload_identity_pool_provider" "ohio" {
  project                            = var.project_id
  workload_identity_pool_id          = google_iam_workload_identity_pool.reader.workload_identity_pool_id
  workload_identity_pool_provider_id = "lucidity-ec2-ohio"
  disabled                           = !var.enable_federation
  aws {
    account_id = var.aws_account_id
  }
  attribute_mapping   = { "google.subject" = "assertion.arn" }
  attribute_condition = local.condition
}

resource "google_service_account_iam_member" "reader" {
  service_account_id = google_service_account.reader.name
  role               = "roles/iam.workloadIdentityUser"
  # The pool's computed name contains its numeric project number.
  member     = "principal://iam.googleapis.com/${google_iam_workload_identity_pool.reader.name}/subject/${local.session_arn}"
  depends_on = [google_iam_workload_identity_pool_provider.ohio]
}

output "service_account_email" {
  value = google_service_account.reader.email
}

output "service_account_unique_id" {
  value = google_service_account.reader.unique_id
}

output "workload_identity_provider" {
  value = google_iam_workload_identity_pool_provider.ohio.name
}
