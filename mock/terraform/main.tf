# MOCK: VPC privada + Aurora PostgreSQL Serverless v2 para testar o pipeline.
# Execução MANUAL (terraform apply nesta pasta). NÃO faz parte do GitHub Actions.
# State local de propósito: ambiente descartável. Gera custo enquanto existir (endpoints de VPC).
terraform {
  required_version = ">= 1.6"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.80" }
  }
}

variable "allowed_account_id" {
  type        = string
  default     = null
  description = "Opcional: trava o apply na conta certa (recomendado)."
}

variable "engine_version" {
  type    = string
  default = "16.11"
}

variable "create_reader" {
  type        = bool
  default     = false
  description = "true cria a réplica de leitura (sem ela o reader endpoint aponta para o writer)."
}

variable "vpc_cidr" {
  type    = string
  default = "10.42.0.0/16"
}

locals {
  cfg     = yamldecode(file("${path.module}/../../config.yaml"))
  cluster = yamldecode(file("${path.module}/../../clusters/core.yaml"))
  name    = local.cluster.cluster_identifier
}

provider "aws" {
  region              = local.cfg.region
  allowed_account_ids = var.allowed_account_id == null ? null : [var.allowed_account_id]
  default_tags {
    tags = { project = "${local.cfg.project}-mock", managed-by = "terraform-manual", purpose = "mock" }
  }
}

data "aws_availability_zones" "this" {
  state = "available"
}

resource "aws_vpc" "this" {
  cidr_block           = var.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = "${local.name}-mock" }
}

resource "aws_subnet" "private" {
  count             = 2
  vpc_id            = aws_vpc.this.id
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, count.index)
  availability_zone = data.aws_availability_zones.this.names[count.index]
  tags              = { Name = "${local.name}-private-${count.index}" }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.this.id
}

resource "aws_route_table_association" "private" {
  count          = 2
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

# Sem NAT: o job alcança os serviços por endpoints
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${local.cfg.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.private.id]
}

resource "aws_vpc_endpoint" "dynamodb" {
  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${local.cfg.region}.dynamodb"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.private.id]
}

resource "aws_security_group" "endpoints" {
  name        = "${local.name}-endpoints"
  description = "HTTPS dos endpoints de VPC"
  vpc_id      = aws_vpc.this.id
}

resource "aws_vpc_security_group_ingress_rule" "endpoints" {
  security_group_id = aws_security_group.endpoints.id
  cidr_ipv4         = var.vpc_cidr
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_endpoint" "interface" {
  for_each            = toset(["secretsmanager", "glue", "logs", "monitoring"])
  vpc_id              = aws_vpc.this.id
  service_name        = "com.amazonaws.${local.cfg.region}.${each.value}"
  vpc_endpoint_type   = "Interface"
  private_dns_enabled = true
  subnet_ids          = [for s in aws_subnet.private : s.id]
  security_group_ids  = [aws_security_group.endpoints.id]
}

# Sem regras inline: a stack do pipeline acrescenta a liberação da 5432
resource "aws_security_group" "aurora" {
  name        = "${local.name}-aurora"
  description = "Aurora mock"
  vpc_id      = aws_vpc.this.id
}

resource "aws_db_subnet_group" "this" {
  name       = local.name
  subnet_ids = [for s in aws_subnet.private : s.id]
}

resource "aws_rds_cluster" "this" {
  cluster_identifier          = local.name
  engine                      = "aurora-postgresql"
  engine_version              = var.engine_version
  database_name               = local.cluster.database
  master_username             = "aurora_admin"
  manage_master_user_password = true # senha só no Secrets Manager
  db_subnet_group_name        = aws_db_subnet_group.this.name
  vpc_security_group_ids      = [aws_security_group.aurora.id]
  storage_encrypted           = true
  enable_http_endpoint        = true # Data API: carregar dados de fora da VPC
  skip_final_snapshot         = true
  deletion_protection         = false

  serverlessv2_scaling_configuration {
    min_capacity             = 0
    max_capacity             = 2
    seconds_until_auto_pause = 600
  }
}

resource "aws_rds_cluster_instance" "this" {
  count               = var.create_reader ? 2 : 1
  identifier          = "${local.name}-${count.index}"
  cluster_identifier  = aws_rds_cluster.this.id
  engine              = aws_rds_cluster.this.engine
  engine_version      = aws_rds_cluster.this.engine_version
  instance_class      = "db.serverless"
  publicly_accessible = false
}

output "cluster_identifier" {
  value = aws_rds_cluster.this.cluster_identifier
}

output "secret_arn" {
  value = aws_rds_cluster.this.master_user_secret[0].secret_arn
}
