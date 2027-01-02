# Deliberately outside both Terranix roots. Only the mock plans call this
# module until storage, authentication and recovery have a separate review.
terraform {
  required_version = ">= 1.10.0, < 2.0.0"
  required_providers {
    cloudflare = { source = "cloudflare/cloudflare", version = "~> 5.22" }
  }
}

variable "matrix_media" {
  description = "Leave null to provision nothing. Supply the owning Cloudflare account ID only for a reviewed private bucket."
  type        = object({ account_id = string })
  default     = null

  validation {
    condition     = var.matrix_media == null || can(regex("^[0-9a-f]{32}$", var.matrix_media.account_id))
    error_message = "Use the 32-character lowercase hexadecimal Cloudflare account ID."
  }
}

resource "cloudflare_r2_bucket" "media" {
  count         = var.matrix_media == null ? 0 : 1
  account_id    = var.matrix_media.account_id
  name          = "lucidity-production-matrix-media"
  location      = "enam"
  storage_class = "Standard"
  force_destroy = false

  lifecycle { prevent_destroy = true }
}

# An explicit private setting on creation is not a drift check. The pinned
# provider does not refresh this resource. Verify both domain types separately.
resource "cloudflare_r2_managed_domain" "media" {
  count       = length(cloudflare_r2_bucket.media)
  account_id  = cloudflare_r2_bucket.media[count.index].account_id
  bucket_name = cloudflare_r2_bucket.media[count.index].name
  enabled     = false

  lifecycle { prevent_destroy = true }
}
