data "aws_rds_cluster" "this" {
  for_each           = local.clusters
  cluster_identifier = each.value.cluster_identifier
}

data "aws_db_subnet_group" "this" {
  for_each = local.clusters
  name     = data.aws_rds_cluster.this[each.key].db_subnet_group_name
}

locals {
  connection = {
    for k, c in local.clusters : k => {
      host      = try(c.use_reader_endpoint, true) ? data.aws_rds_cluster.this[k].reader_endpoint : data.aws_rds_cluster.this[k].endpoint
      port      = data.aws_rds_cluster.this[k].port
      database  = c.database
      secret    = try(c.secret_arn, data.aws_rds_cluster.this[k].master_user_secret[0].secret_arn)
      subnet_id = sort(try(c.subnet_ids, tolist(data.aws_db_subnet_group.this[k].subnet_ids)))[0]
      aurora_sg = try(c.aurora_security_group_id, sort(tolist(data.aws_rds_cluster.this[k].vpc_security_group_ids))[0])
    }
  }
}

data "aws_subnet" "glue" {
  for_each = local.clusters
  id       = local.connection[each.key].subnet_id
}

resource "aws_security_group" "glue" {
  for_each    = local.clusters
  name        = "${local.project}-${each.key}-glue"
  description = "ENIs do Glue para o cluster ${each.key}"
  vpc_id      = data.aws_subnet.glue[each.key].vpc_id
}

# Exigência do Glue: os workers conversam entre si pelo próprio SG
resource "aws_vpc_security_group_ingress_rule" "glue_self" {
  for_each                     = local.clusters
  security_group_id            = aws_security_group.glue[each.key].id
  referenced_security_group_id = aws_security_group.glue[each.key].id
  ip_protocol                  = "tcp"
  from_port                    = 0
  to_port                      = 65535
  description                  = "self-referencing"
}

resource "aws_vpc_security_group_egress_rule" "glue" {
  for_each          = local.clusters
  security_group_id = aws_security_group.glue[each.key].id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
  description       = "Aurora, S3 e endpoints AWS"
}

resource "aws_vpc_security_group_ingress_rule" "aurora" {
  for_each                     = local.clusters
  security_group_id            = local.connection[each.key].aurora_sg
  referenced_security_group_id = aws_security_group.glue[each.key].id
  ip_protocol                  = "tcp"
  from_port                    = local.connection[each.key].port
  to_port                      = local.connection[each.key].port
  description                  = "PostgreSQL a partir do Glue (${local.project}-${each.key})"
}

resource "aws_glue_connection" "this" {
  for_each        = local.clusters
  name            = "${local.project}-${each.key}"
  connection_type = "JDBC"

  connection_properties = {
    JDBC_CONNECTION_URL = "jdbc:postgresql://${local.connection[each.key].host}:${local.connection[each.key].port}/${local.connection[each.key].database}"
    SECRET_ID           = local.connection[each.key].secret
    JDBC_ENFORCE_SSL    = "true"
  }

  physical_connection_requirements {
    subnet_id              = local.connection[each.key].subnet_id
    availability_zone      = data.aws_subnet.glue[each.key].availability_zone
    security_group_id_list = [aws_security_group.glue[each.key].id]
  }
}
