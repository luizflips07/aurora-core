# Plano com a AWS simulada: confere o que os YAMLs geram, sem credenciais.
mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{}" }
  }
  mock_data "aws_rds_cluster" {
    defaults = {
      endpoint               = "writer.example"
      reader_endpoint        = "reader.example"
      port                   = 5432
      db_subnet_group_name   = "aurora-core"
      vpc_security_group_ids = ["sg-aurora"]
      master_user_secret     = [{ secret_arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:x", secret_status = "active", kms_key_id = "k" }]
    }
  }
  mock_data "aws_db_subnet_group" {
    defaults = { subnet_ids = ["subnet-b", "subnet-a"] }
  }
  mock_data "aws_subnet" {
    defaults = { vpc_id = "vpc-1", availability_zone = "us-east-1a" }
  }
  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock" }
  }
  mock_resource "aws_kms_key" {
    defaults = { arn = "arn:aws:kms:us-east-1:123456789012:key/mock" }
  }
  mock_resource "aws_sns_topic" {
    defaults = { arn = "arn:aws:sns:us-east-1:123456789012:mock" }
  }
}

run "gera_recursos_dos_yamls" {
  command = apply

  assert {
    condition     = length(aws_glue_job.table) == length(output.catalog_tables) && length(aws_glue_crawler.schema) >= 1
    error_message = "esperado 1 job por tabela e 1 crawler por schema"
  }
  assert {
    condition     = aws_glue_connection.this["core"].connection_properties.JDBC_CONNECTION_URL == "jdbc:postgresql://reader.example:5432/core"
    error_message = "a conexão deve usar o reader endpoint"
  }
  assert {
    condition     = aws_glue_connection.this["core"].physical_connection_requirements[0].subnet_id == "subnet-a"
    error_message = "subnet da conexão"
  }
  assert {
    condition     = alltrue([for k, j in aws_glue_job.table : j.default_arguments["--target_path"] == "s3://${output.raw_bucket}/aurora/core/public/clientes/" if k == "core/clientes"])
    error_message = "layout do RAW diferente do diagrama"
  }
  assert {
    condition     = alltrue([for k, v in output.catalog_tables : v == "raw_core.public_clientes" if k == "core/clientes"])
    error_message = "nome no catálogo diferente do diagrama"
  }
  assert {
    condition     = alltrue([for k, j in aws_glue_job.table : j.default_arguments["--job-bookmark-option"] == "job-bookmark-disable" if k == "core/produtos"])
    error_message = "full não usa bookmark"
  }
  assert {
    condition     = aws_glue_trigger.start["core"].type == "SCHEDULED"
    error_message = "o cluster tem schedule"
  }
}
