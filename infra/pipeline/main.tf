# Stack aplicada pelo GitHub Actions (deploy.yml). Lê config.yaml, clusters/ e tables/.
terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.80" }
  }
  backend "s3" {}
}

variable "use_permissions_boundary" {
  type        = bool
  default     = true
  description = "Prende as roles ao boundary gha-<project>-boundary (criado por infra/github_oidc). O pipeline exige."
}

variable "notification_emails" {
  type        = string
  default     = ""
  description = "E-mails separados por vírgula (secret ALARM_EMAILS). Vazio = alarms.notification_emails do config.yaml"
}

locals {
  root = "${path.module}/../.."
  cfg  = yamldecode(file("${local.root}/config.yaml"))

  clusters = {
    for f in fileset("${local.root}/clusters", "*.yaml") :
    trimsuffix(f, ".yaml") => yamldecode(file("${local.root}/clusters/${f}"))
  }

  table_files = {
    for f in fileset("${local.root}/tables", "*.yaml") :
    trimsuffix(f, ".yaml") => yamldecode(file("${local.root}/tables/${f}"))
  }

  # chave "<cluster>/<arquivo>"; o cluster é o `source` do arquivo
  tables = {
    for stem, t in local.table_files :
    "${t.source}/${stem}" => merge(t, { cluster = t.source, stem = stem, table = t.table_name })
  }

  project = local.cfg.project
  account = data.aws_caller_identity.current.account_id
  region  = local.cfg.region
  arn     = "arn:${data.aws_partition.current.partition}"
  here    = "${local.region}:${local.account}"

  raw_bucket    = local.cfg.raw.bucket != "" ? local.cfg.raw.bucket : "${local.project}-raw-${local.account}"
  assets_bucket = "${local.raw_bucket}-assets"

  # caminho de cada tabela no RAW
  table_prefix = { for k, t in local.tables : k => "${local.cfg.raw.prefix}/${t.cluster}/${t.schema}/${t.table}" }

  # um crawler por cluster+schema: o table_prefix gera <schema>_<tabela>
  crawlers = {
    for key, keys in { for k, t in local.tables : "${t.cluster}-${t.schema}" => k... } :
    key => {
      cluster = local.tables[keys[0]].cluster
      schema  = local.tables[keys[0]].schema
      tables  = keys
    }
  }

  emails = var.notification_emails != "" ? [for e in split(",", var.notification_emails) : trimspace(e)] : local.cfg.alarms.notification_emails

  boundary = var.use_permissions_boundary ? "${local.arn}:iam::${local.account}:policy/gha-${local.project}-boundary" : null
}

provider "aws" {
  region = local.cfg.region
  default_tags {
    tags = merge(local.cfg.tags, {
      project     = local.cfg.project
      environment = local.cfg.environment
      managed-by  = "terraform"
    })
  }
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
