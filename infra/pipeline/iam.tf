# Uma role de job e uma de crawler por cluster: cada uma só alcança o próprio secret e o próprio prefixo.
data "aws_iam_policy_document" "assume_glue" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["glue.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "job" {
  for_each             = local.clusters
  name                 = "${local.project}-${each.key}-job"
  assume_role_policy   = data.aws_iam_policy_document.assume_glue.json
  permissions_boundary = local.boundary
}

resource "aws_iam_role" "crawler" {
  for_each             = local.clusters
  name                 = "${local.project}-${each.key}-crawler"
  assume_role_policy   = data.aws_iam_policy_document.assume_glue.json
  permissions_boundary = local.boundary
}

data "aws_iam_policy_document" "job" {
  for_each = local.clusters

  statement {
    sid       = "ListBuckets"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation", "s3:GetBucketAcl"]
    resources = [for b in aws_s3_bucket.this : b.arn]
  }
  statement {
    sid       = "ReadScript"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.this["assets"].arn}/scripts/*"]
  }
  statement {
    sid     = "WriteData"
    actions = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = [
      "${aws_s3_bucket.this["raw"].arn}/${local.cfg.raw.prefix}/${each.key}/*",
      "${aws_s3_bucket.this["assets"].arn}/tmp/*",
    ]
  }
  statement {
    sid       = "RawKey"
    actions   = ["kms:GenerateDataKey", "kms:Decrypt"]
    resources = [aws_kms_key.raw.arn]
  }
  statement {
    sid       = "DatabaseSecret"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = [local.connection[each.key].secret]
  }
  statement {
    sid       = "TableConfig"
    actions   = ["dynamodb:Scan"]
    resources = [aws_dynamodb_table.config.arn]
  }
  statement {
    sid       = "IncrementalState"
    actions   = ["dynamodb:GetItem", "dynamodb:PutItem"]
    resources = [aws_dynamodb_table.state.arn]
  }
  statement {
    sid     = "GlueConnectionAndBookmark"
    actions = ["glue:GetConnection", "glue:GetJob", "glue:GetJobRun", "glue:GetJobBookmark"]
    resources = [
      "${local.arn}:glue:${local.here}:catalog",
      aws_glue_connection.this[each.key].arn,
      "${local.arn}:glue:${local.here}:job/${local.project}-${each.key}-*",
    ]
  }
  statement {
    sid = "DescribeNetwork"
    actions = [
      "ec2:DescribeNetworkInterfaces", "ec2:DescribeSecurityGroups", "ec2:DescribeSubnets", "ec2:DescribeVpcs",
      "ec2:DescribeVpcAttribute", "ec2:DescribeVpcEndpoints", "ec2:DescribeRouteTables",
    ]
    resources = ["*"]
  }
  statement {
    sid       = "NetworkInterfaces"
    actions   = ["ec2:CreateNetworkInterface", "ec2:DeleteNetworkInterface"]
    resources = ["*"]
  }
  statement {
    sid       = "TagNetworkInterfaces"
    actions   = ["ec2:CreateTags", "ec2:DeleteTags"]
    resources = ["${local.arn}:ec2:${local.here}:network-interface/*"]
    condition {
      test     = "ForAllValues:StringEquals"
      variable = "aws:TagKeys"
      values   = ["aws-glue-service-resource"]
    }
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
    condition {
      test     = "StringEquals"
      variable = "cloudwatch:namespace"
      values   = ["Glue"]
    }
  }
}

data "aws_iam_policy_document" "crawler" {
  for_each = local.clusters

  statement {
    sid       = "ListRaw"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation"]
    resources = [aws_s3_bucket.this["raw"].arn]
  }
  statement {
    sid       = "ReadRaw"
    actions   = ["s3:GetObject"]
    resources = ["${aws_s3_bucket.this["raw"].arn}/${local.cfg.raw.prefix}/${each.key}/*"]
  }
  statement {
    sid       = "RawKey"
    actions   = ["kms:Decrypt"]
    resources = [aws_kms_key.raw.arn]
  }
  statement {
    sid = "Catalog"
    actions = [
      "glue:GetDatabase", "glue:GetTable", "glue:GetTables", "glue:CreateTable", "glue:UpdateTable",
      "glue:GetPartition", "glue:GetPartitions", "glue:BatchGetPartition", "glue:CreatePartition",
      "glue:BatchCreatePartition", "glue:UpdatePartition", "glue:BatchUpdatePartition",
    ]
    resources = [
      "${local.arn}:glue:${local.here}:catalog",
      aws_glue_catalog_database.raw[each.key].arn,
      "${local.arn}:glue:${local.here}:table/${aws_glue_catalog_database.raw[each.key].name}/*",
    ]
  }
  statement {
    sid       = "Logs"
    actions   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${local.arn}:logs:${local.here}:log-group:/aws-glue/*"]
  }
}

resource "aws_iam_role_policy" "job" {
  for_each = local.clusters
  name     = "job"
  role     = aws_iam_role.job[each.key].id
  policy   = data.aws_iam_policy_document.job[each.key].json
}

resource "aws_iam_role_policy" "crawler" {
  for_each = local.clusters
  name     = "crawler"
  role     = aws_iam_role.crawler[each.key].id
  policy   = data.aws_iam_policy_document.crawler[each.key].json
}
