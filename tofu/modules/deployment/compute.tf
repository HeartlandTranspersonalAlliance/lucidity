variable "instance_type" { type = string }
variable "root_gib" { type = number }
variable "ami_efi" {
  type    = bool
  default = false
}
variable "data_gib" { type = number }

# A new pin affects provisioning only. Never select most_recent during plan or apply.
data "aws_ami" "determinate" {
  count  = local.compute ? 1 : 0
  owners = ["535002876703"]
  filter {
    name   = "image-id"
    values = [var.ami_id]
  }
  filter {
    name   = "name"
    values = ["determinate/nixos/epoch-1/*"]
  }
  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
  filter {
    name   = "state"
    values = ["available"]
  }
  lifecycle {
    precondition {
      condition     = var.ami_id != ""
      error_message = "Discover and review an official AMI before enabling compute."
    }
    postcondition {
      condition     = self.image_id == var.ami_id && self.root_device_type == "ebs" && self.virtualization_type == "hvm" && self.ena_support && (var.ami_efi ? contains(["uefi", "uefi-preferred"], self.boot_mode) : coalesce(self.boot_mode, "legacy-bios") == "legacy-bios")
      error_message = "Require the approved, EBS-backed HVM AMI with ENA and boot mode matching ami.efi."
    }
  }
}

resource "aws_instance" "host" {
  count                  = local.compute ? 1 : 0
  ami                    = data.aws_ami.determinate[0].id
  instance_type          = var.instance_type
  iam_instance_profile   = aws_iam_instance_profile.host.name
  subnet_id              = aws_subnet.host.id
  vpc_security_group_ids = [aws_security_group.host.id]
  # The subnet suppresses auto-assignment. AWS reports the EIP as an
  # association on refresh, so leave the ForceNew instance flag computed.
  disable_api_termination              = true
  instance_initiated_shutdown_behavior = "stop"
  credit_specification { cpu_credits = "standard" }
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "disabled"
  }
  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_gib
    encrypted             = true
    kms_key_id            = aws_kms_key.storage.arn
    delete_on_termination = false
    # Provider default_tags are included on the volume at RunInstances time.
    # A nested tags override would need additional post-launch tagging rights.
  }
  tags = merge(local.tags, { Role = "lucidity" })
  lifecycle {
    prevent_destroy = true
    # The pin seeds new instances. NixOS generations update existing ones.
    ignore_changes = [ami]
  }
}

resource "aws_eip" "host" {
  count      = local.compute ? 1 : 0
  domain     = "vpc"
  instance   = aws_instance.host[0].id
  tags       = local.tags
  depends_on = [aws_route.internet]
  lifecycle { prevent_destroy = true }
}

resource "aws_ebs_volume" "data" {
  count             = local.compute ? 1 : 0
  availability_zone = aws_subnet.host.availability_zone
  size              = var.data_gib
  type              = "gp3"
  encrypted         = true
  kms_key_id        = aws_kms_key.storage.arn
  tags              = merge(local.tags, { Role = "data" })
  lifecycle { prevent_destroy = true }
}

resource "aws_volume_attachment" "data" {
  count                          = local.compute ? 1 : 0
  device_name                    = "/dev/sdf"
  volume_id                      = aws_ebs_volume.data[0].id
  instance_id                    = aws_instance.host[0].id
  force_detach                   = false
  stop_instance_before_detaching = true
}

# Vendor NixOS already runs SSM. A separate operator starts this fixed document
# after the EIP and data disk are attached and a signed release exists.
resource "aws_ssm_document" "bootstrap" {
  count           = local.compute ? 1 : 0
  name            = "lucidity-production-bootstrap"
  document_type   = "Command"
  document_format = "JSON"
  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Provision the protected Lucidity data disk and activate a signed generation"
    mainSteps = [{
      action = "aws:runShellScript"
      name   = "bootstrap"
      inputs = {
        timeoutSeconds = "3600"
        runCommand = [
          "set -eu",
          "umask 077",
          "export PATH=/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:$PATH",
          "export AWS_REGION=${local.region}",
          "export LUCIDITY_BACKUP_BUCKET=${module.restic.bucket_name}",
          "export LUCIDITY_RELEASE_BUCKET=${aws_s3_bucket.releases.bucket}",
          "export LUCIDITY_RELEASE_KEY=${aws_kms_key.signing.arn}",
          "export LUCIDITY_DATA_VOLUME=${aws_ebs_volume.data[0].id}",
          "export NIXPKGS=github:NixOS/nixpkgs/279b4a8275f032c566576b3f181fa0f27197f588",
          "printf '%s' '${filebase64("${path.root}/bootstrap.py")}' | base64 -d > /run/lucidity-bootstrap.py",
          # A generation switch can restart amazon-ssm-agent. PID 1 owns
          # bootstrap, so losing that management session cannot kill activation.
          join(" ", [
            "systemd-run --unit=lucidity-bootstrap --wait --collect --service-type=exec",
            "--setenv=HOME=/root --setenv=PATH --setenv=AWS_REGION --setenv=LUCIDITY_BACKUP_BUCKET",
            "--setenv=LUCIDITY_RELEASE_BUCKET --setenv=LUCIDITY_RELEASE_KEY",
            "--setenv=LUCIDITY_DATA_VOLUME --property=UMask=0077",
            "\"$(command -v nix)\" shell $NIXPKGS#python3 $NIXPKGS#awscli2",
            "$NIXPKGS#util-linux $NIXPKGS#e2fsprogs --command python3 /run/lucidity-bootstrap.py bootstrap"
          ])
        ]
      }
    }]
  })
  depends_on = [aws_volume_attachment.data, aws_eip.host]
}
