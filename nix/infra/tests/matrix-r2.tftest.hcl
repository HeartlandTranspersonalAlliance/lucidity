mock_provider "cloudflare" {}

run "no_matrix_storage_by_default" {
  command = plan
  module { source = "../matrix-r2" }

  assert {
    condition     = length(cloudflare_r2_bucket.media) == 0 && length(cloudflare_r2_managed_domain.media) == 0
    error_message = "The default plan must leave R2 untouched."
  }
}

run "private_matrix_storage" {
  command = plan
  module { source = "../matrix-r2" }

  variables {
    matrix_media = { account_id = "0123456789abcdef0123456789abcdef" }
  }

  assert {
    condition = (
      length(cloudflare_r2_bucket.media) == 1 &&
      cloudflare_r2_bucket.media[0].account_id == var.matrix_media.account_id &&
      cloudflare_r2_bucket.media[0].name == "lucidity-production-matrix-media" &&
      cloudflare_r2_bucket.media[0].location == "enam" &&
      cloudflare_r2_bucket.media[0].storage_class == "Standard" &&
      !cloudflare_r2_bucket.media[0].force_destroy
    )
    error_message = "Plan only the retained Standard media bucket in the reviewed account."
  }

  assert {
    condition = (
      length(cloudflare_r2_managed_domain.media) == 1 &&
      cloudflare_r2_managed_domain.media[0].account_id == var.matrix_media.account_id &&
      cloudflare_r2_managed_domain.media[0].bucket_name == cloudflare_r2_bucket.media[0].name &&
      !cloudflare_r2_managed_domain.media[0].enabled
    )
    error_message = "Keep the bucket's r2.dev endpoint disabled."
  }
}

run "reject_invalid_account" {
  command = plan
  module { source = "../matrix-r2" }

  variables {
    matrix_media = { account_id = "heartlandta.org" }
  }
  expect_failures = [var.matrix_media]
}
