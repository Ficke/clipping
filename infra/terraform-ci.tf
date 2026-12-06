# Roles the Infrastructure workflow (.github/workflows/infra.yml) assumes via
# GitHub OIDC. Each trusts exactly one GitHub environment, and GitHub only
# admits main to either environment, so no branch, fork, or pull request can
# assume them:
#
#   terraform-plan  read-only; plans after every merge that touches infra
#   production      applies; the environment requires the owner's approval
#
# Both are created by the one-time local bootstrap (docs/infrastructure.md),
# after which every change, including to these roles, goes through the
# workflow.

locals {
  terraform_state_bucket = "${var.name}-tfstate"
  terraform_state_key    = "site/terraform.tfstate"
}

data "aws_iam_policy_document" "terraform_trust" {
  for_each = {
    plan  = "terraform-plan"
    apply = "production"
  }

  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repository}:environment:${each.value}"]
    }
  }
}

# ---------- Plan ----------

resource "aws_iam_role" "terraform_plan" {
  name                 = "${var.name}-terraform-plan"
  description          = "Read-only Terraform plan from the GitHub terraform-plan environment"
  assume_role_policy   = data.aws_iam_policy_document.terraform_trust["plan"].json
  max_session_duration = 3600
  tags                 = local.tags
}

resource "aws_iam_role_policy_attachment" "terraform_plan_read_only" {
  role       = aws_iam_role.terraform_plan.name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess"
}

data "aws_iam_policy_document" "terraform_plan" {
  # Planning holds the state lock while it refreshes.
  statement {
    sid       = "StateLock"
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["arn:aws:s3:::${local.terraform_state_bucket}/${local.terraform_state_key}.tflock"]
  }

  # ReadOnlyAccess includes data-plane reads Terraform never needs. Planning
  # reads configuration, not photographs, customer orders, logs, or secrets.
  statement {
    sid    = "DenyDataReads"
    effect = "Deny"
    actions = [
      "s3:GetObject",
      "s3:GetObjectVersion",
    ]
    resources = [
      "${aws_s3_bucket.originals.arn}/*",
      "${aws_s3_bucket.access_logs.arn}/*",
    ]
  }

  statement {
    sid    = "DenyOrderReads"
    effect = "Deny"
    actions = [
      "dynamodb:BatchGetItem",
      "dynamodb:GetItem",
      "dynamodb:GetRecords",
      "dynamodb:PartiQLSelect",
      "dynamodb:Query",
      "dynamodb:Scan",
    ]
    resources = ["${aws_dynamodb_table.commerce_orders.arn}*"]
  }

  statement {
    sid    = "DenySecretReads"
    effect = "Deny"
    actions = [
      "kms:Decrypt",
      "secretsmanager:GetSecretValue",
      "ssm:GetParameter",
      "ssm:GetParameterHistory",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "terraform_plan" {
  name   = "terraform-plan"
  role   = aws_iam_role.terraform_plan.id
  policy = data.aws_iam_policy_document.terraform_plan.json
}

# ---------- Apply ----------

# Scoped to the services and resource names this stack manages. It can create
# and change this project's IAM roles, including its own, so it is effectively
# administrative for this project: the protection is that only an approved
# run of main can assume it.
data "aws_iam_policy_document" "terraform_apply" {
  statement {
    sid     = "State"
    actions = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = [
      "arn:aws:s3:::${local.terraform_state_bucket}/${local.terraform_state_key}",
      "arn:aws:s3:::${local.terraform_state_bucket}/${local.terraform_state_key}.tflock",
    ]
  }

  statement {
    sid     = "ProjectBuckets"
    actions = ["s3:*"]
    resources = [
      "arn:aws:s3:::${var.name}-*",
      "arn:aws:s3:::${var.bucket_name}",
    ]
  }

  # Bucket-level configuration only; object reads stay with the workloads.
  statement {
    sid       = "DenyProjectObjectReads"
    effect    = "Deny"
    actions   = ["s3:GetObject", "s3:GetObjectVersion"]
    resources = ["${aws_s3_bucket.originals.arn}/*", "${aws_s3_bucket.access_logs.arn}/*"]
  }

  statement {
    sid = "ProjectIam"
    actions = [
      "iam:*",
    ]
    resources = [
      "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${var.name}-*",
      aws_iam_openid_connect_provider.github.arn,
    ]
  }

  statement {
    sid       = "ProjectLambdas"
    actions   = ["lambda:*"]
    resources = ["arn:aws:lambda:us-east-1:${data.aws_caller_identity.current.account_id}:function:${var.name}-*"]
  }

  statement {
    sid       = "ProjectTable"
    actions   = ["dynamodb:*"]
    resources = ["arn:aws:dynamodb:us-east-1:${data.aws_caller_identity.current.account_id}:table/${var.name}-*"]
  }

  # Configuration only: Terraform never reads or writes orders.
  statement {
    sid    = "DenyOrderData"
    effect = "Deny"
    actions = [
      "dynamodb:BatchGetItem",
      "dynamodb:BatchWriteItem",
      "dynamodb:DeleteItem",
      "dynamodb:GetItem",
      "dynamodb:PartiQL*",
      "dynamodb:PutItem",
      "dynamodb:Query",
      "dynamodb:Scan",
      "dynamodb:UpdateItem",
    ]
    resources = ["arn:aws:dynamodb:us-east-1:${data.aws_caller_identity.current.account_id}:table/${var.name}-*"]
  }

  statement {
    sid       = "ProjectTopics"
    actions   = ["sns:*"]
    resources = ["arn:aws:sns:us-east-1:${data.aws_caller_identity.current.account_id}:${var.name}-*"]
  }

  statement {
    sid       = "ProjectBuilds"
    actions   = ["codebuild:*"]
    resources = ["arn:aws:codebuild:us-east-1:${data.aws_caller_identity.current.account_id}:project/${var.name}-*"]
  }

  statement {
    sid       = "ApiGateway"
    actions   = ["apigateway:*"]
    resources = ["arn:aws:apigateway:us-east-1::/*"]
  }

  # Edge, DNS, certificates, logging, alarms, and budgets have no useful
  # name-based ARN scoping for the resources and lookups Terraform performs.
  statement {
    sid = "EdgeAndObservability"
    actions = [
      "acm:*",
      "budgets:*",
      "cloudfront:*",
      "cloudwatch:*",
      "logs:*",
      "route53:*",
      "wafv2:*",
      "kms:DescribeKey",
      "kms:ListAliases",
    ]
    resources = ["*"]
  }

  # The SSM parameters hold live Stripe keys and are managed outside Terraform.
  statement {
    sid    = "DenySecrets"
    effect = "Deny"
    actions = [
      "kms:Decrypt",
      "secretsmanager:*",
      "ssm:*",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role" "terraform_apply" {
  name                 = "${var.name}-terraform-apply"
  description          = "Terraform apply from the approval-gated GitHub production environment"
  assume_role_policy   = data.aws_iam_policy_document.terraform_trust["apply"].json
  max_session_duration = 3600
  tags                 = local.tags
}

resource "aws_iam_role_policy" "terraform_apply" {
  name   = "terraform-apply"
  role   = aws_iam_role.terraform_apply.id
  policy = data.aws_iam_policy_document.terraform_apply.json
}

output "terraform_plan_role_arn" {
  value = aws_iam_role.terraform_plan.arn
}

output "terraform_apply_role_arn" {
  value = aws_iam_role.terraform_apply.arn
}
