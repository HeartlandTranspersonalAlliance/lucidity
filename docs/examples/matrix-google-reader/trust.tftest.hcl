mock_provider "google" {
  mock_resource "google_service_account" {
    defaults = {
      name = "projects/example-review/serviceAccounts/lucidity-matrix-reader@example-review.iam.gserviceaccount.com"
    }
  }
  mock_resource "google_iam_workload_identity_pool" {
    defaults = {
      name = "projects/111111111111/locations/global/workloadIdentityPools/lucidity-matrix-reader"
    }
  }
}

variables {
  project_id      = "example-review"
  aws_account_id  = "123456789012"
  aws_role_id     = "AROA00000000000000000"
  aws_instance_id = "i-0123456789abcdef0"
}

run "exact_reader" {
  command = plan

  assert {
    condition = (
      google_iam_workload_identity_pool_provider.ohio.disabled &&
      google_iam_workload_identity_pool_provider.ohio.aws[0].account_id == "123456789012" &&
      google_iam_workload_identity_pool_provider.ohio.attribute_mapping["google.subject"] == "assertion.arn" &&
      google_iam_workload_identity_pool_provider.ohio.attribute_condition == join(" && ", [
        "assertion.account == '123456789012'",
        "assertion.arn == 'arn:aws:sts::123456789012:assumed-role/lucidity-production-nixos-host/i-0123456789abcdef0'",
        "assertion.userid == 'AROA00000000000000000:i-0123456789abcdef0'",
      ])
    )
    error_message = "The default provider must be disabled and require one exact EC2 role session."
  }

  assert {
    condition = (
      google_service_account_iam_member.reader.service_account_id == google_service_account.reader.name &&
      google_service_account_iam_member.reader.role == "roles/iam.workloadIdentityUser" &&
      google_service_account_iam_member.reader.member == "principal://iam.googleapis.com/projects/111111111111/locations/global/workloadIdentityPools/lucidity-matrix-reader/subject/arn:aws:sts::123456789012:assumed-role/lucidity-production-nixos-host/i-0123456789abcdef0"
    )
    error_message = "Bind only the exact session subject on the reader."
  }
}

run "reject_wildcards" {
  command = plan
  variables {
    aws_account_id  = "*"
    aws_role_id     = "AROA*"
    aws_instance_id = "i-*"
  }
  expect_failures = [var.aws_account_id, var.aws_role_id, var.aws_instance_id]
}
