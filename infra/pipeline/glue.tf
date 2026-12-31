resource "aws_glue_catalog_database" "raw" {
  for_each = local.clusters
  name     = "${local.cfg.raw.database_prefix}${each.key}"
}

resource "aws_glue_job" "table" {
  for_each          = local.tables
  name              = "${local.project}-${each.value.cluster}-${each.value.stem}"
  role_arn          = aws_iam_role.job[each.value.cluster].arn
  glue_version      = local.cfg.glue.version
  worker_type       = try(each.value.worker_type, local.cfg.glue.worker_type)
  number_of_workers = try(each.value.number_of_workers, local.cfg.glue.number_of_workers)
  timeout           = local.cfg.glue.timeout_minutes
  max_retries       = local.cfg.glue.max_retries
  connections       = [aws_glue_connection.this[each.value.cluster].name]

  command {
    name            = "glueetl"
    python_version  = "3"
    script_location = "s3://${aws_s3_object.script.bucket}/${aws_s3_object.script.key}"
  }

  # duas execuções simultâneas disputariam o mesmo bookmark
  execution_property {
    max_concurrent_runs = 1
  }

  default_arguments = {
    "--job-bookmark-option"              = each.value.load_type == "incremental" ? "job-bookmark-enable" : "job-bookmark-disable"
    "--TempDir"                          = "s3://${local.assets_bucket}/tmp/"
    "--enable-metrics"                   = "true"
    "--enable-continuous-cloudwatch-log" = "true"
    "--connection_name"                  = aws_glue_connection.this[each.value.cluster].name
    "--source_schema"                    = each.value.schema
    "--source_table"                     = each.value.table
    "--load_type"                        = each.value.load_type
    "--bookmark_keys"                    = jsonencode(try(each.value.bookmark_keys, []))
    "--partition_column"                 = try(each.value.partition_column, "none")
    "--partitions"                       = tostring(try(each.value.partitions, 1))
    "--columns"                          = jsonencode({ for c in each.value.columns : c.name => try(c.type, "string") })
    "--target_path"                      = "s3://${local.raw_bucket}/${local.table_prefix[each.key]}/"
  }

  depends_on = [aws_iam_role_policy.job]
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

  dynamic "actions" {
    for_each = [for k, t in local.tables : k if t.cluster == each.key]
    content {
      job_name = aws_glue_job.table[actions.value].name
    }
  }
}

resource "aws_glue_trigger" "crawl" {
  for_each          = local.clusters
  name              = "${local.project}-${each.key}-crawl"
  workflow_name     = aws_glue_workflow.this[each.key].name
  type              = "CONDITIONAL"
  start_on_creation = true

  predicate {
    logical = "AND"
    dynamic "conditions" {
      for_each = [for k, t in local.tables : k if t.cluster == each.key]
      content {
        job_name = aws_glue_job.table[conditions.value].name
        state    = "SUCCEEDED"
      }
    }
  }

  dynamic "actions" {
    for_each = [for k, c in local.crawlers : k if c.cluster == each.key]
    content {
      crawler_name = aws_glue_crawler.schema[actions.value].name
    }
  }
}
