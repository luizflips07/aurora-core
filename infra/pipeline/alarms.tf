resource "aws_sns_topic" "alarms" {
  name              = "${local.project}-alarms"
  kms_master_key_id = aws_kms_key.alarms.arn
}

# Chave própria: o EventBridge precisa usá-la para publicar no tópico cifrado
resource "aws_kms_key" "alarms" {
  description             = "CMK do tópico de alarmes ${local.project}"
  enable_key_rotation     = true
  deletion_window_in_days = 7
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "AccountIam"
        Effect    = "Allow"
        Principal = { AWS = "${local.arn}:iam::${local.account}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "EventBridge"
        Effect    = "Allow"
        Principal = { Service = "events.amazonaws.com" }
        Action    = ["kms:GenerateDataKey", "kms:Decrypt"]
        Resource  = "*"
      },
    ]
  })
}

resource "aws_sns_topic_subscription" "email" {
  for_each  = toset(local.emails)
  topic_arn = aws_sns_topic.alarms.arn
  protocol  = "email"
  endpoint  = each.value
}

resource "aws_sns_topic_policy" "alarms" {
  arn = aws_sns_topic.alarms.arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "events.amazonaws.com" }
      Action    = "sns:Publish"
      Resource  = aws_sns_topic.alarms.arn
    }]
  })
}

locals {
  failures = {
    jobs = {
      detail_type = "Glue Job State Change"
      detail      = { jobName = [for j in aws_glue_job.extract : j.name], state = ["FAILED", "TIMEOUT", "ERROR"] }
    }
    crawlers = {
      detail_type = "Glue Crawler State Change"
      detail      = { crawlerName = [for c in aws_glue_crawler.schema : c.name], state = ["Failed"] }
    }
  }
}

resource "aws_cloudwatch_event_rule" "failure" {
  for_each = local.failures
  name     = "${local.project}-${each.key}-failed"
  event_pattern = jsonencode({
    source      = ["aws.glue"]
    detail-type = [each.value.detail_type]
    detail      = each.value.detail
  })
}

resource "aws_cloudwatch_event_target" "sns" {
  for_each = local.failures
  rule     = aws_cloudwatch_event_rule.failure[each.key].name
  arn      = aws_sns_topic.alarms.arn
}

output "raw_bucket" {
  value = local.raw_bucket
}

output "workflows" {
  value = [for w in aws_glue_workflow.this : w.name]
}

output "jobs" {
  value = { for k, j in aws_glue_job.extract : k => j.name }
}

output "catalog_tables" {
  value = { for k, t in local.tables : k => "${local.cfg.raw.database_prefix}${t.cluster}.${t.schema}_${t.table}" }
}
