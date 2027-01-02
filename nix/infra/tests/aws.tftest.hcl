mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_resource "aws_kms_key" {
    defaults = { arn = "arn:aws:kms:us-east-2:123456789012:key/00000000-0000-0000-0000-000000000000" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/fixture" }
  }
  mock_resource "aws_instance" {
    defaults = { arn = "arn:aws:ec2:us-east-2:123456789012:instance/i-0123456789abcdef0", id = "i-0123456789abcdef0" }
  }
  mock_resource "aws_ebs_volume" {
    defaults = { id = "vol-0123456789abcdef0" }
  }
  mock_resource "aws_eip" {
    defaults = { public_ip = "192.0.2.8" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_availability_zones" {
    defaults = { names = ["us-east-2a", "us-east-2b"] }
  }
  mock_data "aws_ami" {
    defaults = {
      id                  = "ami-0123456789abcdef0"
      image_id            = "ami-0123456789abcdef0"
      architecture        = "x86_64"
      virtualization_type = "hvm"
      root_device_type    = "ebs"
      ena_support         = true
      boot_mode           = "legacy-bios"
    }
  }
}

mock_provider "cloudflare" {}

variables {
  stage              = "foundation"
  state_key          = "lucidity/production/nixos.tfstate"
  state_bucket       = "lucidity-fixture"
  oidc_provider_arn  = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
  cloudflare_zone_id = "00000000000000000000000000000000"
  ami_id             = "ami-0123456789abcdef0"
  dns = {
    mesh = "mesh.heartlandta.org"
    apps = "apps.heartlandta.org"
  }
  cloudflare_ipv4 = ["173.245.48.0/20"]
  instance_type   = "t3a.medium"
  root_gib        = 40
  data_gib        = 60
}

run "foundation" {
  command = plan
  assert {
    condition     = length(aws_instance.host) == 0 && length(aws_eip.host) == 0 && length(aws_secretsmanager_secret.runtime) == 8
    error_message = "Foundation creates named secret containers only, with no EC2 instance."
  }
  assert {
    condition     = aws_kms_key.signing.key_usage == "SIGN_VERIFY" && aws_kms_key.signing.customer_master_key_spec == "RSA_3072" && aws_s3_bucket_versioning.releases.versioning_configuration[0].status == "Enabled"
    error_message = "Releases need isolated signing and a versioned channel."
  }
  assert {
    condition     = length(aws_ecr_repository.app) == 0 && length(aws_iam_role.publisher) == 0
    error_message = "No private app repositories by default."
  }
}

run "no_floating_image" {
  command = plan
  variables {
    stage  = "compute"
    ami_id = ""
  }
  expect_failures = [data.aws_ami.determinate]
}

run "compute" {
  command = plan
  variables {
    stage = "compute"
  }
  assert {
    condition     = length(aws_instance.host) == 1 && aws_instance.host[0].ami == var.ami_id && length(aws_eip.host) == 1 && aws_instance.host[0].metadata_options[0].http_tokens == "required"
    error_message = "Run one hardened host using the pin."
  }
  assert {
    condition     = aws_instance.host[0].root_block_device[0].encrypted && !aws_instance.host[0].root_block_device[0].delete_on_termination && aws_ebs_volume.data[0].encrypted && aws_ebs_volume.data[0].size == 60 && length(aws_ssm_document.bootstrap) == 1
    error_message = "Retain encrypted root and data volumes plus dedicated SSM bootstrap."
  }
  assert {
    condition     = !aws_subnet.host.map_public_ip_on_launch && strcontains(aws_ssm_document.bootstrap[0].content, "systemd-run --unit=lucidity-bootstrap") && strcontains(aws_iam_role_policy.read["apply"].policy, "ssm:DescribeDocumentPermission")
    error_message = "Compute must use an EIP only, with restart-safe SSM bootstrap and permission to refresh its document."
  }
  assert {
    condition     = length(aws_vpc_security_group_ingress_rule.https) == 0 && length(aws_vpc_security_group_ingress_rule.mesh) == 0 && length(cloudflare_dns_record.origin) == 0
    error_message = "Compute must not be publicly reachable."
  }
}

run "edge" {
  command = plan
  variables {
    stage           = "edge"
    ecr_apps        = { forum = "example/forum" }
    runtime_secrets = ["lucidity/production/forum", "lucidity/production/openpost"]
  }
  assert {
    condition     = cloudflare_dns_record.origin["apps"].proxied && !cloudflare_dns_record.origin["mesh"].proxied && aws_vpc_security_group_ingress_rule.mesh[0].from_port == 4242 && aws_vpc_security_group_ingress_rule.https["173.245.48.0/20"].from_port == 443
    error_message = "Only proxied web traffic and the DNS-only mesh may enter."
  }
  assert {
    condition     = aws_ecr_repository.app["forum"].image_tag_mutability == "IMMUTABLE" && length(aws_iam_role.publisher) == 1 && length(aws_iam_role_policy.inspect_images) == 1 && length(aws_secretsmanager_secret.runtime) == 9
    error_message = "Per-app ECR must isolate publishers."
  }
}

run "matrix_sso_runtime" {
  command = plan
  variables {
    stage           = "edge"
    runtime_secrets = ["lucidity/production/matrix-sso", "lucidity/production/matrix"]
  }
  assert {
    condition = (
      length(aws_secretsmanager_secret.runtime) == 9 &&
      aws_secretsmanager_secret.runtime["matrix-sso"].name == "lucidity/production/matrix-sso" &&
      aws_secretsmanager_secret.runtime["matrix-sso"].kms_key_id == aws_kms_key.storage.arn &&
      anytrue([for statement in jsondecode(aws_iam_role_policy.host.policy).Statement :
        try(contains(statement.Resource, aws_secretsmanager_secret.runtime["matrix-sso"].arn) &&
          statement.Condition.Bool["aws:SecureTransport"] == "true" &&
        toset(statement.Action) == toset(["secretsmanager:DescribeSecret", "secretsmanager:GetSecretValue"]), false)
      ])
    )
    error_message = "Matrix SSO must add only its named container and join the host's existing TLS-only read grant."
  }
}

run "quarantine" {
  command = plan
  variables {
    stage = "quarantine"
  }
  assert {
    condition     = length(aws_instance.host) == 1 && length(aws_volume_attachment.data) == 1 && length(aws_vpc_security_group_ingress_rule.https) == 0 && length(aws_vpc_security_group_ingress_rule.mesh) == 0 && length(cloudflare_dns_record.origin) == 0
    error_message = "Remove public access and retain host state during quarantine."
  }
}
