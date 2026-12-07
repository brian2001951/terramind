terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "ap-northeast-2"
}

data "aws_caller_identity" "current" {}

resource "aws_kms_key" "cds" {
  description             = "Transfer CDS encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_kms_key_policy" "cds" {
  key_id = aws_kms_key.cds.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "Root"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "Services"
        Effect    = "Allow"
        Principal = { Service = ["s3.amazonaws.com", "lambda.amazonaws.com", "sqs.amazonaws.com"] }
        Action    = ["kms:GenerateDataKey*", "kms:Decrypt", "kms:DescribeKey"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
      }
    ]
  })
}

resource "aws_vpc" "cds" {
  cidr_block           = "10.27.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "cds-vpc" }
}

resource "aws_default_security_group" "cds" {
  vpc_id = aws_vpc.cds.id
}

resource "aws_subnet" "cds_private" {
  count             = 2
  vpc_id            = aws_vpc.cds.id
  cidr_block        = cidrsubnet(aws_vpc.cds.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "cds-private-${count.index}" }
}

resource "aws_route_table" "cds_private" {
  vpc_id = aws_vpc.cds.id
}

resource "aws_route_table_association" "cds_private" {
  count          = 2
  subnet_id      = aws_subnet.cds_private[count.index].id
  route_table_id = aws_route_table.cds_private.id
}

resource "aws_vpc_endpoint" "cds_s3" {
  vpc_id            = aws_vpc.cds.id
  service_name      = "com.amazonaws.ap-northeast-2.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.cds_private.id]
}

resource "aws_s3_bucket" "export_in" {
  bucket = "cds-export-in-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "export_in" {
  bucket = aws_s3_bucket.export_in.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.cds.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "export_in" {
  bucket                  = aws_s3_bucket.export_in.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "export_in" {
  bucket = aws_s3_bucket.export_in.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket" "external_in" {
  bucket = "cds-external-in-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "external_in" {
  bucket = aws_s3_bucket.external_in.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.cds.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "external_in" {
  bucket                  = aws_s3_bucket.external_in.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "external_in" {
  bucket = aws_s3_bucket.external_in.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket" "external_out" {
  bucket = "cds-external-out-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "external_out" {
  bucket = aws_s3_bucket.external_out.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.cds.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "external_out" {
  bucket                  = aws_s3_bucket.external_out.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "external_out" {
  bucket = aws_s3_bucket.external_out.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_sqs_queue" "export_stage" {
  name                       = "cds-export_stage"
  kms_master_key_id          = aws_kms_key.cds.arn
  visibility_timeout_seconds = 120
}

resource "aws_sqs_queue_policy" "export_stage" {
  queue_url = aws_sqs_queue.export_stage.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "s3.amazonaws.com" }
      Action    = "sqs:SendMessage"
      Resource  = aws_sqs_queue.export_stage.arn
      Condition = { ArnEquals = { "aws:SourceArn" = aws_s3_bucket.export_in.arn } }
    }]
  })
}

resource "aws_s3_bucket_notification" "export_in" {
  bucket = aws_s3_bucket.export_in.id
  queue {
    queue_arn = aws_sqs_queue.export_stage.arn
    events    = ["s3:ObjectCreated:*"]
  }
  depends_on = [aws_sqs_queue_policy.export_stage]
}

data "aws_iam_policy_document" "export_stage_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "export_stage" {
  name               = "export-stage-role"
  assume_role_policy = data.aws_iam_policy_document.export_stage_assume.json
}

resource "aws_iam_role_policy_attachment" "export_stage_vpc" {
  role       = aws_iam_role.export_stage.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy_attachment" "export_stage_xray" {
  role       = aws_iam_role.export_stage.name
  policy_arn = "arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

resource "aws_iam_role_policy" "export_stage" {
  name = "export-stage-access"
  role = aws_iam_role.export_stage.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.export_in.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = "${aws_s3_bucket.external_in.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:GetQueueAttributes"]
        Resource = aws_sqs_queue.export_stage.arn
      },
      {
        Effect   = "Allow"
        Action   = ["sqs:SendMessage"]
        Resource = aws_sqs_queue.export_stage_dlq.arn
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = aws_kms_key.cds.arn
      }
    ]
  })
}

resource "aws_security_group" "export_stage_fn" {
  name        = "export-stage-fn-sg"
  description = "export_stage inspector"
  vpc_id      = aws_vpc.cds.id
  egress {
    description     = "HTTPS to S3 and SQS endpoints"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = ["0.0.0.0/0"]
  }
}

resource "aws_sqs_queue" "export_stage_dlq" {
  name              = "export-stage-dlq"
  kms_master_key_id = aws_kms_key.cds.arn
}

resource "aws_signer_signing_profile" "export_stage" {
  platform_id = "AWSLambda-SHA384-ECDSA"
  name_prefix = "export_stage"
}

resource "aws_lambda_code_signing_config" "export_stage" {
  allowed_publishers {
    signing_profile_version_arns = [aws_signer_signing_profile.export_stage.version_arn]
  }
  policies {
    untrusted_artifact_on_deployment = "Enforce"
  }
}

resource "aws_lambda_function" "export_stage" {
  function_name                  = "export-stage"
  role                           = aws_iam_role.export_stage.arn
  runtime                        = "python3.12"
  handler                        = "lambda_function.lambda_handler"
  filename                       = "lambda.zip"
  source_code_hash               = filebase64sha256("lambda.zip")
  timeout                        = 60
  reserved_concurrent_executions = 10
  kms_key_arn                    = aws_kms_key.cds.arn
  code_signing_config_arn        = aws_lambda_code_signing_config.export_stage.arn
  environment {
    variables = { DEST_BUCKET = aws_s3_bucket.external_in.bucket }
  }

  vpc_config {
    subnet_ids         = aws_subnet.cds_private[*].id
    security_group_ids = [aws_security_group.export_stage_fn.id]
  }

  dead_letter_config {
    target_arn = aws_sqs_queue.export_stage_dlq.arn
  }

  tracing_config {
    mode = "Active"
  }
}

resource "aws_lambda_event_source_mapping" "export_stage" {
  event_source_arn = aws_sqs_queue.export_stage.arn
  function_name    = aws_lambda_function.export_stage.arn
  batch_size       = 5
}

resource "aws_sqs_queue" "external_stage" {
  name                       = "cds-external_stage"
  kms_master_key_id          = aws_kms_key.cds.arn
  visibility_timeout_seconds = 120
}

resource "aws_sqs_queue_policy" "external_stage" {
  queue_url = aws_sqs_queue.external_stage.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "s3.amazonaws.com" }
      Action    = "sqs:SendMessage"
      Resource  = aws_sqs_queue.external_stage.arn
      Condition = { ArnEquals = { "aws:SourceArn" = aws_s3_bucket.external_in.arn } }
    }]
  })
}

resource "aws_s3_bucket_notification" "external_in" {
  bucket = aws_s3_bucket.external_in.id
  queue {
    queue_arn = aws_sqs_queue.external_stage.arn
    events    = ["s3:ObjectCreated:*"]
  }
  depends_on = [aws_sqs_queue_policy.external_stage]
}

data "aws_iam_policy_document" "external_stage_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "external_stage" {
  name               = "external-stage-role"
  assume_role_policy = data.aws_iam_policy_document.external_stage_assume.json
}

resource "aws_iam_role_policy_attachment" "external_stage_vpc" {
  role       = aws_iam_role.external_stage.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy_attachment" "external_stage_xray" {
  role       = aws_iam_role.external_stage.name
  policy_arn = "arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

resource "aws_iam_role_policy" "external_stage" {
  name = "external-stage-access"
  role = aws_iam_role.external_stage.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.external_in.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = "${aws_s3_bucket.external_out.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:GetQueueAttributes"]
        Resource = aws_sqs_queue.external_stage.arn
      },
      {
        Effect   = "Allow"
        Action   = ["sqs:SendMessage"]
        Resource = aws_sqs_queue.external_stage_dlq.arn
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = aws_kms_key.cds.arn
      }
    ]
  })
}

resource "aws_security_group" "external_stage_fn" {
  name        = "external-stage-fn-sg"
  description = "external_stage inspector"
  vpc_id      = aws_vpc.cds.id
  egress {
    description     = "HTTPS to S3 and SQS endpoints"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = ["0.0.0.0/0"]
  }
}

resource "aws_sqs_queue" "external_stage_dlq" {
  name              = "external-stage-dlq"
  kms_master_key_id = aws_kms_key.cds.arn
}

resource "aws_signer_signing_profile" "external_stage" {
  platform_id = "AWSLambda-SHA384-ECDSA"
  name_prefix = "external_stage"
}

resource "aws_lambda_code_signing_config" "external_stage" {
  allowed_publishers {
    signing_profile_version_arns = [aws_signer_signing_profile.external_stage.version_arn]
  }
  policies {
    untrusted_artifact_on_deployment = "Enforce"
  }
}

resource "aws_lambda_function" "external_stage" {
  function_name                  = "external-stage"
  role                           = aws_iam_role.external_stage.arn
  runtime                        = "python3.12"
  handler                        = "lambda_function.lambda_handler"
  filename                       = "lambda.zip"
  source_code_hash               = filebase64sha256("lambda.zip")
  timeout                        = 60
  reserved_concurrent_executions = 10
  kms_key_arn                    = aws_kms_key.cds.arn
  code_signing_config_arn        = aws_lambda_code_signing_config.external_stage.arn
  environment {
    variables = { DEST_BUCKET = aws_s3_bucket.external_out.bucket }
  }

  vpc_config {
    subnet_ids         = aws_subnet.cds_private[*].id
    security_group_ids = [aws_security_group.external_stage_fn.id]
  }

  dead_letter_config {
    target_arn = aws_sqs_queue.external_stage_dlq.arn
  }

  tracing_config {
    mode = "Active"
  }
}

resource "aws_lambda_event_source_mapping" "external_stage" {
  event_source_arn = aws_sqs_queue.external_stage.arn
  function_name    = aws_lambda_function.external_stage.arn
  batch_size       = 5
}

resource "aws_security_group" "sqs_vpce" {
  name        = "sqs-vpce-sg"
  description = "SQS interface endpoint"
  vpc_id      = aws_vpc.cds.id
  ingress {
    description     = "HTTPS from VPC"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.cds.cidr_block]
  }
}

resource "aws_vpc_endpoint" "sqs" {
  vpc_id              = aws_vpc.cds.id
  service_name        = "com.amazonaws.ap-northeast-2.sqs"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = aws_subnet.cds_private[*].id
  security_group_ids  = [aws_security_group.sqs_vpce.id]
  private_dns_enabled = true
}
