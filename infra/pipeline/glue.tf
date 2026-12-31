resource "aws_glue_catalog_database" "raw" {
  for_each = local.clusters
  name     = "${local.cfg.raw.database_prefix}${each.key}"
}

# Parâmetros de cada tabela (gravados a partir de tables/*.yaml) e o ponto onde cada incremental parou
resource "aws_dynamodb_table" "config" {
  name         = "${local.project}-tables"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "table_key"

  attribute {
    name = "table_key"
    type = "S"
  }

  point_in_time_recovery {
    enabled = true
  }
}

# Escrita só pelo job: o Terraform não cria itens aqui, para um apply não voltar o incremental
resource "aws_dynamodb_table" "state" {
  name         = "${local.project}-state"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "table_key"

  attribute {
    name = "table_key"
    type = "S"
  }

  point_in_time_recovery {
    enabled = true
  }
}

resource "aws_dynamodb_table_item" "table" {
  for_each   = local.tables
  table_name = aws_dynamodb_table.config.name
  hash_key   = aws_dynamodb_table.config.hash_key
  item = jsonencode({
    table_key = { S = each.key }
    cluster   = { S = each.value.cluster }
    config    = { S = jsonencode(local.table_files[each.value.stem]) }
  })
}

# Um job genérico por cluster (a conexão e a role são por cluster). Tamanho = o maior pedido pelas tabelas
resource "aws_glue_job" "extract" {
  for_each     = local.clusters
  name         = "${local.project}-${each.key}-extract"
  role_arn     = aws_iam_role.job[each.key].arn
  glue_version = local.cfg.glue.version
  worker_type = contains(
    [for t in local.tables : try(t.worker_type, local.cfg.glue.worker_type) if t.cluster == each.key], "G.2X"
  ) ? "G.2X" : local.cfg.glue.worker_type
  number_of_workers = max(local.cfg.glue.number_of_workers, [
    for t in local.tables : try(t.number_of_workers, local.cfg.glue.number_of_workers) if t.cluster == each.key
  ]...)
  timeout     = local.cfg.glue.timeout_minutes
  max_retries = local.cfg.glue.max_retries
  connections = [aws_glue_connection.this[each.key].name]

  command {
    name            = "glueetl"
    python_version  = "3"
    script_location = "s3://${aws_s3_object.script.bucket}/${aws_s3_object.script.key}"
  }

  # duas execuções simultâneas leriam o mesmo ponto do incremental e duplicariam linhas
  execution_property {
    max_concurrent_runs = 1
  }

  default_arguments = {
    "--job-bookmark-option"              = "job-bookmark-disable"
    "--TempDir"                          = "s3://${local.assets_bucket}/tmp/"
    "--enable-metrics"                   = "true"
    "--enable-continuous-cloudwatch-log" = "true"
    "--connection_name"                  = aws_glue_connection.this[each.key].name
    "--cluster"                          = each.key
    "--config_table"                     = aws_dynamodb_table.config.name
    "--state_table"                      = aws_dynamodb_table.state.name
    "--target_root"                      = "s3://${local.raw_bucket}/${local.cfg.raw.prefix}"
    "--region"                           = local.region
  }

  depends_on = [aws_iam_role_policy.job, aws_dynamodb_table_item.table]
}

resource "aws_glue_crawler" "schema" {
  for_each      = local.crawlers
  name          = "${local.project}-${each.key}"
  role          = aws_iam_role.crawler[each.value.cluster].arn
  database_name = aws_glue_catalog_database.raw[each.value.cluster].name
  table_prefix  = "${each.value.schema}_"

  dynamic "s3_target" {
    for_each = sort(each.value.tables)
    content {
      path = "s3://${aws_s3_bucket.this["raw"].id}/${local.table_prefix[s3_target.value]}/"
    }
  }

  schema_change_policy {
    update_behavior = "UPDATE_IN_DATABASE"
    delete_behavior = "LOG"
  }

  configuration = jsonencode({
    Version       = 1.0
    CrawlerOutput = { Partitions = { AddOrUpdateBehavior = "InheritFromTable" } }
  })

  depends_on = [aws_iam_role_policy.crawler]
}

# Workflow por cluster: trigger (cron) -> jobs -> (todos com sucesso) -> crawlers
resource "aws_glue_workflow" "this" {
  for_each            = local.clusters
  name                = "${local.project}-${each.key}"
  max_concurrent_runs = 1
}

resource "aws_glue_trigger" "start" {
  for_each          = local.clusters
  name              = "${local.project}-${each.key}-start"
  workflow_name     = aws_glue_workflow.this[each.key].name
  type              = try(each.value.schedule, "") != "" ? "SCHEDULED" : "ON_DEMAND"
  schedule          = try(each.value.schedule, "") != "" ? each.value.schedule : null
  start_on_creation = try(each.value.schedule, "") != "" ? true : null

  actions {
    job_name = aws_glue_job.extract[each.key].name
  }
}

resource "aws_glue_trigger" "crawl" {
  for_each          = local.clusters
  name              = "${local.project}-${each.key}-crawl"
  workflow_name     = aws_glue_workflow.this[each.key].name
  type              = "CONDITIONAL"
  start_on_creation = true

  predicate {
    conditions {
      job_name = aws_glue_job.extract[each.key].name
      state    = "SUCCEEDED"
    }
  }

  dynamic "actions" {
    for_each = [for k, c in local.crawlers : k if c.cluster == each.key]
    content {
      crawler_name = aws_glue_crawler.schema[actions.value].name
    }
  }
}
