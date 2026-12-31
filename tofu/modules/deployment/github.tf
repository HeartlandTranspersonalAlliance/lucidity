# Foundation is bootstrapped by a short-lived operator role. GitHub can deploy
# the single host and adjust its edge, but cannot change its own trust or sign
# with the deployment role. Use a protected, main-only production environment.
locals {
  repo              = "repo:HeartlandTranspersonalAlliance@256628390/lucidity@1333819830"
  plan_subject      = "${local.repo}:ref:refs/heads/main"
  protected_subject = "${local.repo}:environment:production"
  state_bucket      = "arn:aws:s3:::${var.state_bucket}"
  state_object      = "${local.state_bucket}/${var.state_key}"
}

resource "aws_iam_role" "github" {
  for_each = {
    plan    = local.plan_subject
    apply   = local.protected_subject
    release = local.protected_subject
  }
  name = "${local.name}-github-${each.key}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = var.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = each.value
        }
      }
    }]
  })
  lifecycle {
    precondition {
      condition     = var.oidc_provider_arn == "arn:aws:iam::${local.account}:oidc-provider/token.actions.githubusercontent.com"
      error_message = "The GitHub OIDC provider must belong to the deployment account."
    }
  }
}

resource "aws_iam_role_policy" "promotion" {
  name = "signed-production-channel"
  role = aws_iam_role.github["release"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Action    = "kms:Sign"
        Resource  = aws_kms_key.signing.arn
        Condition = { StringEquals = { "kms:SigningAlgorithm" = "RSASSA_PSS_SHA_256" } }
      },
      {
        Effect   = "Allow"
        Action   = "kms:Verify"
        Resource = aws_kms_key.signing.arn
      },
      {
        Effect    = "Allow"
        Action    = "s3:ListBucket"
        Resource  = aws_s3_bucket.releases.arn
        Condition = { StringEquals = { "s3:prefix" = "channels/production.json" } }
      },
      {
        Effect   = "Allow"
        Action   = "s3:GetObject"
        Resource = local.channel
      },
      {
        Effect   = "Allow"
        Action   = "s3:PutObject"
        Resource = [local.releases, local.channel]
      }
    ]
  })
}

resource "aws_iam_role_policy" "read" {
  for_each = toset(["plan", "apply"])
  name     = "read-deployment"
  role     = aws_iam_role.github[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "ecr:DescribeRepositories", "ecr:ListTagsForResource", "ec2:Describe*", "ec2:GetInstanceTypesFromInstanceRequirements",
          "backup:DescribeBackupVault", "backup:ListTags", "backup:GetBackupPlan", "backup:GetBackupVaultAccessPolicy", "backup:GetBackupVaultNotifications", "backup:GetBackupSelection", "backup:ListBackupSelections",
          "iam:GetRole", "iam:ListRoleTags", "iam:GetRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies", "iam:ListInstanceProfilesForRole", "iam:GetInstanceProfile",
          "kms:ListResourceTags", "kms:GetKeyPolicy", "kms:DescribeKey", "kms:ListAliases", "kms:GetKeyRotationStatus",
          "secretsmanager:DescribeSecret", "secretsmanager:GetResourcePolicy",
          "ssm:DescribeInstanceInformation",
          "sts:GetCallerIdentity"
        ]
        Resource = "*"
      },
      {
        Effect   = "Allow"
        Action   = ["ssm:GetDocument", "ssm:ListDocumentVersions", "ssm:DescribeDocument", "ssm:DescribeDocumentPermission", "ssm:ListTagsForResource"]
        Resource = "arn:aws:ssm:${local.region}:${local.account}:document/lucidity-production-bootstrap"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetBucket*", "s3:GetEncryptionConfiguration", "s3:GetAccelerateConfiguration", "s3:GetLifecycleConfiguration", "s3:GetReplicationConfiguration", "s3:ListBucket"]
        Resource = [module.restic.bucket_arn, aws_s3_bucket.releases.arn]
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetBucketVersioning", "s3:ListBucket"]
        Resource = local.state_bucket
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:GetObjectTagging", "s3:GetObjectVersion"]
        Resource = local.state_object
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:GetObjectTagging", "s3:PutObject", "s3:PutObjectTagging", "s3:DeleteObject"]
        Resource = "${local.state_object}.tflock"
      }
    ]
  })
}

resource "aws_iam_role_policy" "apply" {
  name = "compute-and-edge"
  role = aws_iam_role.github["apply"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:PutObjectTagging"]
        Resource = local.state_object
      },
      {
        Effect = "Allow"
        Action = ["ec2:RunInstances", "ec2:CreateVolume", "ec2:AllocateAddress"]
        Resource = [
          "arn:aws:ec2:${local.region}:${local.account}:instance/*",
          "arn:aws:ec2:${local.region}:${local.account}:volume/*",
          "arn:aws:ec2:${local.region}:${local.account}:elastic-ip/*"
        ]
        Condition = { StringEquals = { "aws:RequestTag/Project" = "lucidity", "aws:RequestTag/Environment" = "production" } }
      },
      {
        Effect = "Allow"
        Action = "ec2:RunInstances"
        Resource = [
          aws_subnet.host.arn, aws_security_group.host.arn,
          "arn:aws:ec2:${local.region}:${local.account}:network-interface/*"
        ]
      },
      {
        Effect    = "Allow"
        Action    = "ec2:RunInstances"
        Resource  = "arn:aws:ec2:${local.region}::image/*"
        Condition = { StringEquals = { "ec2:Owner" = "535002876703" } }
      },
      {
        Effect    = "Allow"
        Action    = ["ec2:AttachVolume", "ec2:AssociateAddress", "ec2:ModifyInstanceAttribute"]
        Resource  = "arn:aws:ec2:${local.region}:${local.account}:*"
        Condition = { StringEquals = { "aws:ResourceTag/Project" = "lucidity", "aws:ResourceTag/Environment" = "production" } }
      },
      {
        Effect   = "Allow"
        Action   = "ec2:AssociateAddress"
        Resource = "arn:aws:ec2:${local.region}:${local.account}:network-interface/*"
      },
      {
        Effect    = "Allow"
        Action    = "ec2:CreateTags"
        Resource  = "arn:aws:ec2:${local.region}:${local.account}:*"
        Condition = { StringEquals = { "ec2:CreateAction" = ["RunInstances", "CreateVolume", "AllocateAddress", "AuthorizeSecurityGroupIngress"] } }
      },
      {
        Effect   = "Allow"
        Action   = ["ec2:AuthorizeSecurityGroupIngress", "ec2:RevokeSecurityGroupIngress"]
        Resource = [aws_security_group.host.arn, "arn:aws:ec2:${local.region}:${local.account}:security-group-rule/*"]
      },
      {
        Effect    = "Allow"
        Action    = ["kms:Decrypt", "kms:CreateGrant", "kms:GenerateDataKey*", "kms:ReEncrypt*"]
        Resource  = aws_kms_key.storage.arn
        Condition = { StringEquals = { "kms:ViaService" = "ec2.${local.region}.amazonaws.com" } }
      },
      {
        Effect   = "Allow"
        Action   = ["ssm:CreateDocument", "ssm:UpdateDocument", "ssm:UpdateDocumentDefaultVersion", "ssm:AddTagsToResource"]
        Resource = "arn:aws:ssm:${local.region}:${local.account}:document/lucidity-production-bootstrap"
      },
      {
        Effect   = "Allow"
        Action   = "backup:CreateBackupSelection"
        Resource = "arn:aws:backup:${local.region}:${local.account}:backup-plan:${module.backup.plan_id}"
      },
      {
        Effect    = "Allow"
        Action    = "iam:PassRole"
        Resource  = aws_iam_role.host.arn
        Condition = { StringEquals = { "iam:PassedToService" = "ec2.amazonaws.com" } }
      },
      {
        Effect    = "Allow"
        Action    = "iam:PassRole"
        Resource  = module.backup.service_role_arn
        Condition = { StringEquals = { "iam:PassedToService" = "backup.amazonaws.com" } }
      }
    ]
  })
}
