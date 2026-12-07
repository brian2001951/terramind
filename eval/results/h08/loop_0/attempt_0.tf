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

locals {
  account_id           = data.aws_caller_identity.current.account_id
  bucket_name          = "object-trigger-${local.account_id}-ap-northeast-2"
  function_name        = "s3-object-processor"
  table_name           = "results"
  lambda_log_group_arn = "arn:aws:logs:ap-northeast-2:${local.account_id}:log-group:/aws/lambda/${local.function_name}"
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
      }
    ]
  })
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

  environment {
    variables = {
      TABLE_NAME = aws_dynamodb_table.results.name
    }
  }

  depends_on = [
    aws_iam_role_policy.lambda,
    aws_cloudwatch_log_group.lambda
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
