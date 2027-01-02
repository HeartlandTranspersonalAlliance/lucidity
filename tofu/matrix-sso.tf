# Existing edge secret. Resolve its generated ARN from metadata only. An
# already-managed resource is a no-op on subsequent plans. Fresh foundations
# still create their secret containers through the normal runtime contract.
data "aws_secretsmanager_secret" "matrix_sso" {
  for_each = var.stage == "edge" ? toset(["matrix-sso"]) : toset([])
  name     = "lucidity/production/${each.key}"
}

import {
  for_each = data.aws_secretsmanager_secret.matrix_sso
  to       = module.deployment.aws_secretsmanager_secret.runtime[each.key]
  id       = each.value.arn
}
