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

data "aws_region" "current" {}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  function_name       = "example-python312-function"
  log_group_name      = "/aws/lambda/${local.function_name}"
  flow_log_group_name = "/aws/vpc-flow-logs/${local.function_name}"
}

resource "aws_kms_key" "logs" {
  description         = "KMS key for ${local.function_name} CloudWatch log groups"
  enable_key_rotation = true

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "EnableIAMUserPermissions"
        Effect = "Allow"
        Principal = {
          AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"
        }
        Action   = "kms:*"
        Resource = "*"
      },
      {
        Sid    = "AllowCloudWatchLogsUse"
        Effect = "Allow"
        Principal = {
          Service = "logs.${data.aws_region.current.name}.amazonaws.com"
        }
        Action = [
          "kms:Encrypt*",
          "kms:Decrypt*",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:Describe*"
        ]
        Resource = "*"
        Condition = {
          ArnLike = {
            "kms:EncryptionContext:aws:logs:arn" = "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:${local.log_group_name}"
          }
        }
      },
      {
        Sid    = "AllowVpcFlowLogsCloudWatchUse"
        Effect = "Allow"
        Principal = {
          Service = "logs.${data.aws_region.current.name}.amazonaws.com"
        }
        Action = [
          "kms:Encrypt*",
          "kms:Decrypt*",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
          "kms:Describe*"
        ]
        Resource = "*"
        Condition = {
          ArnLike = {
            "kms:EncryptionContext:aws:logs:arn" = "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:${local.flow_log_group_name}"
          }
        }
      }
    ]
  })
}

resource "aws_cloudwatch_log_group" "lambda" {
  name              = local.log_group_name
  retention_in_days = 14
  kms_key_id        = aws_kms_key.logs.arn
}

# ---------------------------------------------------------------------------
# Dead Letter Queue (encrypted at rest with SQS-managed SSE)
# ---------------------------------------------------------------------------

resource "aws_sqs_queue" "dlq" {
  name                      = "${local.function_name}-dlq"
  sqs_managed_sse_enabled   = true
  message_retention_seconds = 1209600
}

# ---------------------------------------------------------------------------
# Code signing (signing profile + code signing config)
# Note: policy is "Warn" so that the existing unsigned lambda.zip keeps deploying.
# Switch to "Enforce" once artifacts are signed with the signing profile above.
# ---------------------------------------------------------------------------

resource "aws_signer_signing_profile" "lambda" {
  name        = "example_python312_function_signing"
  platform_id = "AWSLambda-SHA384-ECDSA"
}

resource "aws_lambda_code_signing_config" "this" {
  description = "Code signing config for ${local.function_name}"

  allowed_publishers {
    signing_profile_version_arns = [aws_signer_signing_profile.lambda.version_arn]
  }

  policies {
    untrusted_artifact_on_deployment = "Warn"
  }
}

# ---------------------------------------------------------------------------
# VPC for the Lambda function
# ---------------------------------------------------------------------------

resource "aws_vpc" "lambda" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = false

  tags = {
    Name = "${local.function_name}-vpc"
  }
}

# Lock down the default security group (no ingress, no egress)
resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.lambda.id
}

resource "aws_subnet" "lambda" {
  count                   = 2
  vpc_id                  = aws_vpc.lambda.id
  cidr_block              = cidrsubnet(aws_vpc.lambda.cidr_block, 8, count.index + 1)
  availability_zone       = data.aws_availability_zones.available.names[count.index]
  map_public_ip_on_launch = false

  tags = {
    Name = "${local.function_name}-subnet-${count.index + 1}"
  }
}

# No ingress and no egress rules: the function does not need network access.
resource "aws_security_group" "lambda" {
  name        = "${local.function_name}-sg"
  description = "Security group for ${local.function_name}; no inbound or outbound traffic"
  vpc_id      = aws_vpc.lambda.id
}

# VPC flow logs (encrypted log group)
resource "aws_cloudwatch_log_group" "vpc_flow" {
  name              = local.flow_log_group_name
  retention_in_days = 14
  kms_key_id        = aws_kms_key.logs.arn
}

data "aws_iam_policy_document" "vpc_flow_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["vpc-flow-logs.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "vpc_flow" {
  name               = "${local.function_name}-vpc-flow-role"
  assume_role_policy = data.aws_iam_policy_document.vpc_flow_assume_role.json
}

data "aws_iam_policy_document" "vpc_flow_logging" {
  statement {
    sid    = "WriteFlowLogs"
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
      "logs:DescribeLogStreams"
    ]
    resources = [
      aws_cloudwatch_log_group.vpc_flow.arn,
      "${aws_cloudwatch_log_group.vpc_flow.arn}:*"
    ]
  }
}

resource "aws_iam_role_policy" "vpc_flow" {
  name   = "${local.function_name}-vpc-flow-logging"
  role   = aws_iam_role.vpc_flow.id
  policy = data.aws_iam_policy_document.vpc_flow_logging.json
}

resource "aws_flow_log" "vpc" {
  vpc_id               = aws_vpc.lambda.id
  traffic_type         = "ALL"
  log_destination_type = "cloud-watch-logs"
  log_destination      = aws_cloudwatch_log_group.vpc_flow.arn
  iam_role_arn         = aws_iam_role.vpc_flow.arn
}

# ---------------------------------------------------------------------------
# Lambda execution role
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "lambda_assume_role" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "lambda" {
  name               = "${local.function_name}-exec-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_assume_role.json
}

data "aws_iam_policy_document" "lambda_logging" {
  statement {
    sid    = "WriteToOwnLogGroup"
    effect = "Allow"
    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents"
    ]
    resources = [
      "arn:aws:logs:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:log-group:${local.log_group_name}:*"
    ]
  }
}

resource "aws_iam_role_policy" "lambda_logging" {
  name   = "${local.function_name}-logging"
  role   = aws_iam_role.lambda.id
  policy = data.aws_iam_policy_document.lambda_logging.json
}

data "aws_iam_policy_document" "lambda_additional" {
  # Send failed invocations to the DLQ only
  statement {
    sid       = "SendToDeadLetterQueue"
    effect    = "Allow"
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.dlq.arn]
  }

  # ENI creation against the function's own subnets and security group
  statement {
    sid    = "CreateLambdaNetworkInterfaceOnSubnetsAndSecurityGroup"
    effect = "Allow"
    actions = [
      "ec2:CreateNetworkInterface"
    ]
    resources = concat(
      aws_subnet.lambda[*].arn,
      [aws_security_group.lambda.arn]
    )
  }

  # ENI creation/deletion restricted to network interfaces inside this VPC
  statement {
    sid    = "ManageLambdaNetworkInterfacesInVpc"
    effect = "Allow"
    actions = [
      "ec2:CreateNetworkInterface",
      "ec2:DeleteNetworkInterface"
    ]
    resources = [
      "arn:aws:ec2:${data.aws_region.current.name}:${data.aws_caller_identity.current.account_id}:network-interface/*"
    ]
    condition {
      test     = "ArnEquals"
      variable = "ec2:Vpc"
      values   = [aws_vpc.lambda.arn]
    }
  }

  # Read-only describe calls: these actions do not support resource-level permissions
  statement {
    sid    = "DescribeLambdaNetworkResources"
    effect = "Allow"
    actions = [
      "ec2:DescribeNetworkInterfaces",
      "ec2:DescribeSubnets",
      "ec2:DescribeSecurityGroups"
    ]
    resources = ["*"]
  }

  # X-Ray tracing: PutTraceSegments/PutTelemetryRecords do not support resource-level
  # permissions, so the statement is constrained to the deployment region instead.
  statement {
    sid    = "XRayTracing"
    effect = "Allow"
    actions = [
      "xray:PutTraceSegments",
      "xray:PutTelemetryRecords"
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [data.aws_region.current.name]
    }
  }
}

resource "aws_iam_role_policy" "lambda_additional" {
  name   = "${local.function_name}-additional"
  role   = aws_iam_role.lambda.id
  policy = data.aws_iam_policy_document.lambda_additional.json
}

# ---------------------------------------------------------------------------
# Lambda function
# ---------------------------------------------------------------------------

resource "aws_lambda_function" "this" {
  function_name    = local.function_name
  role             = aws_iam_role.lambda.arn
  runtime          = "python3.12"
  handler          = "lambda_function.lambda_handler"
  filename         = "lambda.zip"
  source_code_hash = filebase64sha256("lambda.zip")
  timeout          = 30
  memory_size      = 256

  reserved_concurrent_executions = 10
  code_signing_config_arn        = aws_lambda_code_signing_config.this.arn

  tracing_config {
    mode = "Active"
  }

  dead_letter_config {
    target_arn = aws_sqs_queue.dlq.arn
  }

  vpc_config {
    subnet_ids         = aws_subnet.lambda[*].id
    security_group_ids = [aws_security_group.lambda.id]
  }

  depends_on = [
    aws_cloudwatch_log_group.lambda,
    aws_iam_role_policy.lambda_logging,
    aws_iam_role_policy.lambda_additional,
    aws_flow_log.vpc
  ]
}
