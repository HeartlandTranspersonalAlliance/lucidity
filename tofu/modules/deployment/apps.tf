variable "ecr_apps" {
  type    = map(string)
  default = {}
  validation {
    condition = alltrue([for name, repo in var.ecr_apps :
      can(regex("^[a-z][a-z0-9-]{0,23}$", name)) &&
      can(regex("^[a-zA-Z0-9-]+(@[0-9]+)?/[a-zA-Z0-9_.-]+(@[0-9]+)?$", repo))
    ])
    error_message = "Map short lowercase application names to an exact GitHub owner/repository subject."
  }
}

resource "aws_ecr_repository" "app" {
  for_each             = var.ecr_apps
  name                 = "lucidity/apps/${each.key}"
  image_tag_mutability = "IMMUTABLE"
  image_scanning_configuration { scan_on_push = true }
  lifecycle { prevent_destroy = true }
}

resource "aws_iam_role" "publisher" {
  for_each = var.ecr_apps
  name     = "${local.name}-publish-${each.key}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = var.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = "repo:${each.value}:ref:refs/heads/main"
        }
      }
    }]
  })
}

locals {
  ecr_auth = { Effect = "Allow", Action = "ecr:GetAuthorizationToken", Resource = "*" }
  ecr_pull = ["ecr:BatchCheckLayerAvailability", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer"]
}

resource "aws_iam_role_policy" "publisher" {
  for_each = var.ecr_apps
  role     = aws_iam_role.publisher[each.key].id
  name     = "push-${each.key}"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [local.ecr_auth, {
      Effect   = "Allow"
      Action   = concat(local.ecr_pull, ["ecr:InitiateLayerUpload", "ecr:UploadLayerPart", "ecr:CompleteLayerUpload", "ecr:PutImage", "ecr:DescribeImages"])
      Resource = aws_ecr_repository.app[each.key].arn
    }]
  })
}

resource "aws_iam_role_policy" "pull" {
  count = length(var.ecr_apps) == 0 ? 0 : 1
  role  = aws_iam_role.host.id
  name  = "pull-app-images"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [local.ecr_auth, {
      Effect   = "Allow"
      Action   = local.ecr_pull
      Resource = [for app in aws_ecr_repository.app : app.arn]
    }]
  })
}

output "ecr_push_roles" { value = { for name, role in aws_iam_role.publisher : name => role.arn } }
output "ecr_urls" { value = { for name, app in aws_ecr_repository.app : name => app.repository_url } }

resource "aws_iam_role_policy" "inspect_images" {
  count = length(var.ecr_apps) == 0 ? 0 : 1
  role  = aws_iam_role.github["plan"].id
  name  = "inspect-app-digests"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "ecr:DescribeImages"
      Resource = [for app in aws_ecr_repository.app : app.arn]
    }]
  })
}
