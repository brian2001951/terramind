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

data "aws_availability_zones" "available" {
  state = "available"
}

data "aws_prefix_list" "s3" {
  name = "com.amazonaws.ap-northeast-2.s3"
}

data "aws_prefix_list" "dynamodb" {
  name = "com.amazonaws.ap-northeast-2.dynamodb"
}

locals {
  account_id           = data.aws_caller_identity.current.account_id
  bucket_name          = "object-trigger-${local.account_id}-ap-northeast-2"
  function_name        = "s3-object-processor"
  table_name           = "results"
  lambda_log_group_arn = "arn:aws:logs:ap-northeast-2:${local.account_id}:log-group:/aws/lambda/${local.function_name}"
  signing_profile_name = replace(local.function_name, "-", "_")
  interface_endpoints  = toset(["logs", "sqs", "xray"])
}

# ---------------------------------------------------------------------------
# KMS key (Lambda environment variable encryption)
# ---------------------------------------------------------------------------
resource "aws_kms_key" "lambda_env" {
  description         = "CMK for ${local.function_name} environment variables"
  enable_key_rotation = true
}

resource "aws_kms_alias" "lambda_env" {
  name          = "alias/${local.function_name}-env"
  target_key_id = aws_kms_key.lambda_env.key_id
}

# ---------------------------------------------------------------------------
# S3 bucket (trigger source)
# ---------------------------------------------------------------------------
resource "aws_s3_bucket" "trigger" {
  bucket = local.bucket_name
}

resource "aws_s3_bucket_public_access_block" "trigger" {
  bucket                  = aws_s3_bucket.trigger.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "trigger" {
  bucket = aws_s3_bucket.trigger.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_versioning" "trigger" {
  bucket = aws_s3_bucket.trigger.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "trigger" {
  bucket = aws_s3_bucket.trigger.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_policy" "trigger_tls_only" {
  bucket = aws_s3_bucket.trigger.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource = [
          aws_s3_bucket.trigger.arn,
          "${aws_s3_bucket.trigger.arn}/*"
        ]
        Condition = {
          Bool = {
            "aws:SecureTransport" = "false"
          }
        }
      }
    ]
  })

  depends_on = [aws_s3_bucket_public_access_block.trigger]
}

# ---------------------------------------------------------------------------
# DynamoDB table (results)
# ---------------------------------------------------------------------------
resource "aws_dynamodb_table" "results" {
  name         = local.table_name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "id"

  attribute {
    name = "id"
    type = "S"
  }

  point_in_time_recovery {
    enabled = true
  }

  server_side_encryption {
    enabled = true
  }
}

# ---------------------------------------------------------------------------
# Dead letter queue
# ---------------------------------------------------------------------------
resource "aws_sqs_queue" "dlq" {
  name                    = "${local.function_name}-dlq"
  sqs_managed_sse_enabled = true
}

# ---------------------------------------------------------------------------
# Networking (private VPC for Lambda, no internet egress)
# ---------------------------------------------------------------------------
resource "aws_vpc" "lambda" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true
}

# Lock down the default security group (no rules)
resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.lambda.id
}

resource "aws_subnet" "private" {
  count             = 2
  vpc_id            = aws_vpc.lambda.id
  cidr_block        = cidrsubnet(aws_vpc.lambda.cidr_block, 8, count.index + 1)
  availability_zone = data.aws_availability_zones.available.names[count.index]
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.lambda.id
}

resource "aws_route_table_association" "private" {
  count          = 2
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

resource "aws_flow_log" "vpc" {
  vpc_id               = aws_vpc.lambda.id
  traffic_type         = "ALL"
  log_destination_type = "cloud-watch-logs"
  log_destination      = aws_cloudwatch_log_group.vpc_flow.arn
  iam_role_arn         = aws_iam_role.vpc_flow.arn
}

resource "aws_cloudwatch_log_group" "vpc_flow" {
  name              = "/aws/vpc-flow-logs/${local.function_name}"
  retention_in_days = 30
}

resource "aws_iam_role" "vpc_flow" {
  name = "${local.function_name}-vpc-flow-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "vpc-flow-logs.amazonaws.com" }
        Action    = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_iam_role_policy" "vpc_flow" {
  name = "${local.function_name}-vpc-flow-policy"
  role = aws_iam_role.vpc_flow.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "WriteFlowLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
        Resource = "${aws_cloudwatch_log_group.vpc_flow.arn}:*"
      }
    ]
  })
}

# Gateway endpoints (S3 and DynamoDB) - no internet path required
resource "aws_vpc_endpoint" "s3" {
  vpc_id            = aws_vpc.lambda.id
  service_name      = "com.amazonaws.ap-northeast-2.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.private.id]
}

resource "aws_vpc_endpoint" "dynamodb" {
  vpc_id            = aws_vpc.lambda.id
  service_name      = "com.amazonaws.ap-northeast-2.dynamodb"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.private.id]
}

# Security group for Lambda: HTTPS egress only
resource "aws_security_group" "lambda" {
  name        = "${local.function_name}-sg"
  description = "Egress-only SG for ${local.function_name}"
  vpc_id      = aws_vpc.lambda.id

  egress {
    description     = "HTTPS to S3 and DynamoDB gateway endpoints"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    prefix_list_ids = [data.aws_prefix_list.s3.id, data.aws_prefix_list.dynamodb.id]
  }

  egress {
    description = "HTTPS to interface endpoints in VPC"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [aws_vpc.lambda.cidr_block]
  }
}

# Security group for interface endpoints: accept HTTPS only from Lambda SG
resource "aws_security_group" "endpoints" {
  name        = "${local.function_name}-endpoints-sg"
  description = "Allow HTTPS from ${local.function_name} to interface endpoints"
  vpc_id      = aws_vpc.lambda.id

  ingress {
    description     = "HTTPS from Lambda"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    security_groups = [aws_security_group.lambda.id]
  }
}

# Interface endpoints for CloudWatch Logs, SQS (DLQ), and X-Ray
resource "aws_vpc_endpoint" "interface" {
  for_each = local.interface_endpoints

  vpc_id              = aws_vpc.lambda.id
  service_name        = "com.amazonaws.ap-northeast-2.${each.key}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = aws_subnet.private[*].id
  security_group_ids  = [aws_security_group.endpoints.id]
  private_dns_enabled = true
}

# ---------------------------------------------------------------------------
# Code signing (Lambda code signing config)
# ---------------------------------------------------------------------------
resource "aws_signer_signing_profile" "lambda" {
  name        = local.signing_profile_name
  platform_id = "AWSLambda-SHA384-ECDSA"
}

resource "aws_lambda_code_signing_config" "processor" {
  description = "Code signing for ${local.function_name}"

  allowed_publishers {
    signing_profile_version_arns = [aws_signer_signing_profile.lambda.version_arn]
  }

  policies {
    untrusted_artifact_on_deployment = "Enforce"
  }
}

# ---------------------------------------------------------------------------
# Lambda execution role (least privilege)
# ---------------------------------------------------------------------------
resource "aws_iam_role" "lambda" {
  name = "${local.function_name}-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Principal = { Service = "lambda.amazonaws.com" }
        Action    = "sts:AssumeRole"
      }
    ]
  })
}

resource "aws_iam_role_policy" "lambda" {
  name = "${local.function_name}-policy"
  role = aws_iam_role.lambda.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "WriteOwnLogs"
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "${local.lambda_log_group_arn}:*"
      },
      {
        Sid      = "ReadTriggerObjects"
        Effect   = "Allow"
        Action   = ["s3:GetObject"]
        Resource = "${aws_s3_bucket.trigger.arn}/*"
      },
      {
        Sid      = "WriteResultsOnly"
        Effect   = "Allow"
        Action   = ["dynamodb:PutItem"]
        Resource = aws_dynamodb_table.results.arn
      },
      {
        Sid      = "SendToDeadLetterQueueOnly"
        Effect   = "Allow"
        Action   = ["sqs:SendMessage"]
        Resource = aws_sqs_queue.dlq.arn
      }
    ]
  })
}

# ENI management for VPC-attached Lambda (AWS managed, scoped by service)
resource "aws_iam_role_policy_attachment" "lambda_vpc_access" {
  role       = aws_iam_role.lambda.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

# X-Ray write-only access (AWS managed)
resource "aws_iam_role_policy_attachment" "lambda_xray" {
  role       = aws_iam_role.lambda.name
  policy_arn = "arn:aws:iam::aws:policy/AWSXrayWriteOnlyAccess"
}

# ---------------------------------------------------------------------------
# Lambda function (Python, from lambda.zip)
# ---------------------------------------------------------------------------
resource "aws_cloudwatch_log_group" "lambda" {
  name              = "/aws/lambda/${local.function_name}"
  retention_in_days = 30
}

resource "aws_lambda_function" "processor" {
  function_name    = local.function_name
  filename         = "lambda.zip"
  source_code_hash = filebase64sha256("lambda.zip")
  handler          = "lambda_function.lambda_handler"
  runtime          = "python3.12"
  role             = aws_iam_role.lambda.arn
  timeout          = 30
  memory_size      = 256

  reserved_concurrent_executions = 10
  code_signing_config_arn        = aws_lambda_code_signing_config.processor.arn
  kms_key_arn                    = aws_kms_key.lambda_env.arn

  tracing_config {
    mode = "Active"
  }

  dead_letter_config {
    target_arn = aws_sqs_queue.dlq.arn
  }

  vpc_config {
    subnet_ids         = aws_subnet.private[*].id
    security_group_ids = [aws_security_group.lambda.id]
  }

  environment {
    variables = {
      TABLE_NAME = aws_dynamodb_table.results.name
    }
  }

  depends_on = [
    aws_iam_role_policy.lambda,
    aws_iam_role_policy_attachment.lambda_vpc_access,
    aws_iam_role_policy_attachment.lambda_xray,
    aws_cloudwatch_log_group.lambda,
    aws_vpc_endpoint.interface,
    aws_vpc_endpoint.s3,
    aws_vpc_endpoint.dynamodb
  ]
}

# ---------------------------------------------------------------------------
# Allow S3 to invoke the Lambda function (scoped to this bucket only)
# ---------------------------------------------------------------------------
resource "aws_lambda_permission" "allow_s3" {
  statement_id   = "AllowExecutionFromS3Bucket"
  action         = "lambda:InvokeFunction"
  function_name  = aws_lambda_function.processor.function_name
  principal      = "s3.amazonaws.com"
  source_arn     = aws_s3_bucket.trigger.arn
  source_account = local.account_id
}

# ---------------------------------------------------------------------------
# S3 event notification: object created -> Lambda
# ---------------------------------------------------------------------------
resource "aws_s3_bucket_notification" "object_created" {
  bucket = aws_s3_bucket.trigger.id

  lambda_function {
    lambda_function_arn = aws_lambda_function.processor.arn
    events              = ["s3:ObjectCreated:*"]
  }

  depends_on = [aws_lambda_permission.allow_s3]
}
