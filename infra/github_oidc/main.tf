# Conexão OIDC GitHub Actions -> AWS. Aplicada À MÃO, uma vez (o pipeline não a gerencia,
# para não poder alterar as próprias permissões).
terraform {
  required_version = ">= 1.11"
  required_providers {
    aws      = { source = "hashicorp/aws", version = "~> 5.80" }
    external = { source = "hashicorp/external", version = "~> 2.3" }
  }
  backend "s3" {}
}

variable "github_repository" {
  type        = string
  description = "dono/repositorio autorizado a assumir as roles"
  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "Use o formato dono/repositorio (sem curingas)."
  }
}

variable "github_subject_prefix" {
  type        = string
  default     = ""
  description = "Início do `sub` quando o repositório usa subject imutável (repo:<dono>@<id>/<repo>@<id>)"
  validation {
    condition     = var.github_subject_prefix == "" || can(regex("^repo:[A-Za-z0-9_.-]+@[0-9]+/[A-Za-z0-9_.-]+@[0-9]+$", var.github_subject_prefix))
    error_message = "Use repo:<dono>@<id>/<repositorio>@<id> (sem curingas)."
  }
}

variable "state_bucket" {
  type        = string
  description = "Bucket do state do Terraform (o mesmo de TFSTATE_BUCKET)"
}

variable "create_oidc_provider" {
  type        = bool
  default     = null
  description = "Vazio = detecta: cria o provedor se não existir, senão reaproveita."
}

variable "python_command" {
  type    = string
  default = "python"
}

locals {
  cfg       = yamldecode(file("${path.module}/../../config.yaml"))
  project   = local.cfg.project
  region    = local.cfg.region
  account   = data.aws_caller_identity.current.account_id
  arn       = "arn:${data.aws_partition.current.partition}"
  here      = "${local.region}:${local.account}"
  bucket    = local.cfg.raw.bucket != "" ? local.cfg.raw.bucket : "${local.project}-raw-${local.account}"
  buckets   = ["${local.arn}:s3:::${local.bucket}", "${local.arn}:s3:::${local.bucket}-assets"]
  objects   = [for b in local.buckets : "${b}/*"]
  db        = local.cfg.raw.database_prefix
  state_key = "${local.project}/pipeline.tfstate"
  boundary  = "${local.arn}:iam::${local.account}:policy/gha-${local.project}-boundary"

  subject      = var.github_subject_prefix != "" ? var.github_subject_prefix : "repo:${var.github_repository}"
  oidc_owner   = "${var.state_bucket}/${var.github_repository}"
  create_oidc  = var.create_oidc_provider != null ? var.create_oidc_provider : data.external.oidc_provider[0].result.create == "true"
  provider_arn = local.create_oidc ? aws_iam_openid_connect_provider.github[0].arn : "${local.arn}:iam::${local.account}:oidc-provider/token.actions.githubusercontent.com"

  # role -> environment do GitHub que pode assumi-la
  roles = { plan = "aws-plan", deploy = "aws-prod" }
}

data "external" "oidc_provider" {
  count   = var.create_oidc_provider == null ? 1 : 0
  program = [var.python_command, "${path.module}/find_oidc_provider.py"]
  query = {
    owner   = local.oidc_owner
    project = local.project
  }
}

provider "aws" {
  region = local.region
  default_tags {
    tags = merge(local.cfg.tags, { project = local.project, managed-by = "terraform", layer = "ci" })
  }
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

resource "aws_iam_openid_connect_provider" "github" {
  count           = local.create_oidc ? 1 : 0
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1"]
  tags            = { oidc-stack = local.oidc_owner }
}

data "aws_iam_policy_document" "trust" {
  for_each = local.roles
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${local.subject}:environment:${each.value}"]
    }
  }
}

# ---------- Teto das roles que o pipeline cria (job e crawler do Glue) ----------
data "aws_iam_policy_document" "boundary" {
  statement {
    sid       = "Data"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation", "s3:GetBucketAcl", "s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = concat(local.buckets, local.objects)
  }
  statement {
    sid       = "ProjectKeys"
    actions   = ["kms:GenerateDataKey", "kms:Decrypt"]
    resources = ["${local.arn}:kms:${local.here}:key/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/project"
      values   = [local.project]
    }
  }
  statement {
    sid       = "Dynamo"
    actions   = ["dynamodb:Scan", "dynamodb:GetItem", "dynamodb:PutItem"]
    resources = ["${local.arn}:dynamodb:${local.here}:table/${local.project}-*"]
  }
  statement {
    sid       = "Secrets"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = ["${local.arn}:secretsmanager:${local.here}:secret:*"]
  }
  statement {
    sid = "Glue"
    actions = [
      "glue:GetConnection", "glue:GetJob", "glue:GetJobRun", "glue:GetJobBookmark",
      "glue:GetDatabase", "glue:GetTable", "glue:GetTables", "glue:CreateTable", "glue:UpdateTable",
      "glue:GetPartition", "glue:GetPartitions", "glue:BatchGetPartition", "glue:CreatePartition",
      "glue:BatchCreatePartition", "glue:UpdatePartition", "glue:BatchUpdatePartition",
    ]
    resources = [
      "${local.arn}:glue:${local.here}:catalog",
      "${local.arn}:glue:${local.here}:connection/${local.project}-*",
      "${local.arn}:glue:${local.here}:job/${local.project}-*",
      "${local.arn}:glue:${local.here}:database/${local.db}*",
      "${local.arn}:glue:${local.here}:table/${local.db}*",
    ]
  }
  statement {
    sid = "Network"
    actions = [
      "ec2:DescribeNetworkInterfaces", "ec2:DescribeSecurityGroups", "ec2:DescribeSubnets", "ec2:DescribeVpcs",
      "ec2:DescribeVpcAttribute", "ec2:DescribeVpcEndpoints", "ec2:DescribeRouteTables",
      "ec2:CreateNetworkInterface", "ec2:DeleteNetworkInterface", "ec2:CreateTags", "ec2:DeleteTags",
    ]
    resources = ["*"]
  }
  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${local.arn}:logs:${local.here}:log-group:/aws-glue/*"]
  }
  statement {
    sid       = "Metrics"
    actions   = ["cloudwatch:PutMetricData"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "boundary" {
  name   = "gha-${local.project}-boundary"
  policy = data.aws_iam_policy_document.boundary.json
}

# ---------- Leitura (plan e teste de conexão no PR) ----------
data "aws_iam_policy_document" "read" {
  statement {
    sid       = "StateRead"
    actions   = ["s3:ListBucket", "s3:GetObject"]
    resources = ["${local.arn}:s3:::${var.state_bucket}", "${local.arn}:s3:::${var.state_bucket}/${local.state_key}"]
  }
  statement {
    sid       = "DynamoRead"
    actions   = ["dynamodb:Describe*", "dynamodb:ListTagsOfResource", "dynamodb:GetItem"]
    resources = ["${local.arn}:dynamodb:${local.here}:table/${local.project}-*"]
  }
  statement {
    sid = "Describe"
    actions = [
      "rds:DescribeDBClusters", "rds:DescribeDBSubnetGroups", "rds:ListTagsForResource",
      "ec2:Describe*", "glue:GetConnection", "glue:GetDatabase", "glue:GetJob", "glue:GetCrawler",
      "glue:GetTrigger", "glue:GetWorkflow", "glue:GetTags", "kms:DescribeKey", "kms:GetKeyPolicy",
      "kms:GetKeyRotationStatus", "kms:ListResourceTags", "kms:ListAliases", "sns:GetTopicAttributes",
      "sns:GetSubscriptionAttributes", "sns:ListTagsForResource", "events:DescribeRule",
      "events:ListTargetsByRule", "events:ListTagsForResource", "secretsmanager:DescribeSecret",
    ]
    resources = ["*"]
  }
  statement {
    sid = "ProjectBuckets"
    actions = [
      "s3:ListBucket", "s3:GetBucket*", "s3:GetAccelerateConfiguration", "s3:GetEncryptionConfiguration",
      "s3:GetLifecycleConfiguration", "s3:GetReplicationConfiguration", "s3:GetObject", "s3:GetObjectTagging",
    ]
    resources = concat(local.buckets, ["${local.arn}:s3:::${local.bucket}-assets/scripts/*"])
  }
  statement {
    sid       = "ProjectRoles"
    actions   = ["iam:GetRole", "iam:GetRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies"]
    resources = ["${local.arn}:iam::${local.account}:role/${local.project}-*"]
  }
}

# Data API no teste de conexão (lê information_schema). Só sob aprovação do environment aws-plan.
data "aws_iam_policy_document" "data_api" {
  statement {
    actions   = ["rds-data:ExecuteStatement"]
    resources = ["${local.arn}:rds:${local.here}:cluster:*"]
  }
  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = ["${local.arn}:secretsmanager:${local.here}:secret:rds!cluster-*"]
  }
}

# ---------- Escrita (deploy) ----------
data "aws_iam_policy_document" "write" {
  statement {
    sid       = "StateWrite"
    actions   = ["s3:PutObject"]
    resources = ["${local.arn}:s3:::${var.state_bucket}/${local.state_key}"]
  }
  statement {
    sid       = "StateLock"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["${local.arn}:s3:::${var.state_bucket}/${local.state_key}.tflock"]
  }
  statement {
    sid = "Buckets"
    actions = [
      "s3:CreateBucket", "s3:DeleteBucket", "s3:PutBucketPolicy", "s3:DeleteBucketPolicy",
      "s3:PutBucketPublicAccessBlock", "s3:PutBucketTagging", "s3:PutBucketVersioning",
      "s3:PutEncryptionConfiguration", "s3:PutLifecycleConfiguration",
    ]
    resources = local.buckets
  }
  statement {
    sid       = "Script"
    actions   = ["s3:PutObject", "s3:PutObjectTagging", "s3:DeleteObject"]
    resources = ["${local.arn}:s3:::${local.bucket}-assets/scripts/*"]
  }
  statement {
    sid = "Glue"
    actions = [
      "glue:CreateConnection", "glue:UpdateConnection", "glue:DeleteConnection",
      "glue:CreateDatabase", "glue:UpdateDatabase", "glue:DeleteDatabase",
      "glue:CreateJob", "glue:UpdateJob", "glue:DeleteJob",
      "glue:CreateCrawler", "glue:UpdateCrawler", "glue:DeleteCrawler",
      "glue:CreateTrigger", "glue:UpdateTrigger", "glue:DeleteTrigger", "glue:StartTrigger", "glue:StopTrigger",
      "glue:CreateWorkflow", "glue:UpdateWorkflow", "glue:DeleteWorkflow",
      "glue:TagResource", "glue:UntagResource",
    ]
    resources = concat(
      ["${local.arn}:glue:${local.here}:catalog"],
      [for kind in ["connection", "job", "crawler", "trigger", "workflow"] : "${local.arn}:glue:${local.here}:${kind}/${local.project}-*"],
      [for kind in ["database", "table", "userDefinedFunction"] : "${local.arn}:glue:${local.here}:${kind}/${local.db}*"],
    )
  }
  # A regra da 5432 vai no SG do Aurora, que não é deste projeto: não dá para restringir por tag
  statement {
    sid = "SecurityGroups"
    actions = [
      "ec2:CreateSecurityGroup", "ec2:DeleteSecurityGroup", "ec2:CreateTags", "ec2:DeleteTags",
      "ec2:AuthorizeSecurityGroupIngress", "ec2:AuthorizeSecurityGroupEgress",
      "ec2:RevokeSecurityGroupIngress", "ec2:RevokeSecurityGroupEgress",
    ]
    resources = [for kind in ["vpc", "security-group", "security-group-rule"] : "${local.arn}:ec2:${local.here}:${kind}/*"]
  }
  statement {
    sid       = "KmsCreateTagged"
    actions   = ["kms:CreateKey"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/project"
      values   = [local.project]
    }
  }
  statement {
    sid       = "KmsAliases"
    actions   = ["kms:CreateAlias", "kms:UpdateAlias", "kms:DeleteAlias"]
    resources = ["${local.arn}:kms:${local.here}:alias/${local.project}-*"]
  }
  statement {
    sid = "KmsProjectKeys"
    actions = [
      "kms:PutKeyPolicy", "kms:EnableKeyRotation", "kms:UpdateKeyDescription", "kms:TagResource", "kms:UntagResource",
      "kms:ScheduleKeyDeletion", "kms:CreateAlias", "kms:UpdateAlias", "kms:DeleteAlias", "kms:CreateGrant",
      "kms:GenerateDataKey", "kms:Decrypt",
    ]
    resources = ["${local.arn}:kms:${local.here}:key/*"]
    condition {
      test     = "StringEquals"
      variable = "aws:ResourceTag/project"
      values   = [local.project]
    }
  }
  statement {
    sid       = "RolesOnlyWithBoundary"
    actions   = ["iam:CreateRole", "iam:PutRolePolicy", "iam:DeleteRolePolicy", "iam:PutRolePermissionsBoundary"]
    resources = ["${local.arn}:iam::${local.account}:role/${local.project}-*"]
    condition {
      test     = "StringEquals"
      variable = "iam:PermissionsBoundary"
      values   = [local.boundary]
    }
  }
  statement {
    sid = "Roles"
    actions = [
      "iam:UpdateRole", "iam:UpdateAssumeRolePolicy", "iam:DeleteRole", "iam:TagRole", "iam:UntagRole",
      "iam:ListInstanceProfilesForRole",
    ]
    resources = ["${local.arn}:iam::${local.account}:role/${local.project}-*"]
  }
  statement {
    sid       = "PassOnlyToGlue"
    actions   = ["iam:PassRole"]
    resources = ["${local.arn}:iam::${local.account}:role/${local.project}-*"]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["glue.amazonaws.com"]
    }
  }
  statement {
    sid = "Alarms"
    actions = [
      "sns:CreateTopic", "sns:DeleteTopic", "sns:SetTopicAttributes", "sns:Subscribe", "sns:Unsubscribe",
      "sns:ListSubscriptionsByTopic", "sns:TagResource", "sns:UntagResource",
      "events:PutRule", "events:DeleteRule", "events:PutTargets", "events:RemoveTargets",
      "events:TagResource", "events:UntagResource",
    ]
    resources = [
      "${local.arn}:sns:${local.here}:${local.project}-*",
      "${local.arn}:events:${local.here}:rule/${local.project}-*",
    ]
  }
}

# Política à parte: a principal do deploy já está perto do limite de 6144 caracteres do IAM
data "aws_iam_policy_document" "write_dynamo" {
  statement {
    sid       = "RunWorkflow"
    actions   = ["glue:StartWorkflowRun", "glue:GetWorkflowRun"]
    resources = ["${local.arn}:glue:${local.here}:workflow/${local.project}-*"]
  }
  statement {
    sid = "DynamoWrite"
    actions = [
      "dynamodb:CreateTable", "dynamodb:UpdateTable", "dynamodb:DeleteTable", "dynamodb:UpdateContinuousBackups",
      "dynamodb:TagResource", "dynamodb:UntagResource", "dynamodb:PutItem", "dynamodb:UpdateItem",
      "dynamodb:DeleteItem",
    ]
    resources = ["${local.arn}:dynamodb:${local.here}:table/${local.project}-*"]
  }
}

resource "aws_iam_policy" "write_dynamo" {
  name   = "gha-${local.project}-deploy-dynamodb"
  policy = data.aws_iam_policy_document.write_dynamo.json
}

resource "aws_iam_role_policy_attachment" "write_dynamo" {
  role       = aws_iam_role.this["deploy"].name
  policy_arn = aws_iam_policy.write_dynamo.arn
}

data "aws_iam_policy_document" "role" {
  for_each = local.roles
  source_policy_documents = each.key == "deploy" ? [
    data.aws_iam_policy_document.read.json, data.aws_iam_policy_document.write.json,
    ] : [
    data.aws_iam_policy_document.read.json, data.aws_iam_policy_document.data_api.json,
  ]
}

# Prefixo "gha-" fica fora do padrão <project>-* que a própria role pode alterar
resource "aws_iam_role" "this" {
  for_each           = local.roles
  name               = "gha-${local.project}-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.trust[each.key].json
}

resource "aws_iam_policy" "this" {
  for_each = local.roles
  name     = "gha-${local.project}-${each.key}"
  policy   = data.aws_iam_policy_document.role[each.key].json
}

resource "aws_iam_role_policy_attachment" "this" {
  for_each   = local.roles
  role       = aws_iam_role.this[each.key].name
  policy_arn = aws_iam_policy.this[each.key].arn
}

output "plan_role_arn" {
  description = "Secret AWS_PLAN_ROLE_ARN"
  value       = aws_iam_role.this["plan"].arn
}

output "deploy_role_arn" {
  description = "Secret AWS_DEPLOY_ROLE_ARN"
  value       = aws_iam_role.this["deploy"].arn
}
