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

resource "aws_kms_key" "inet" {
  description             = "Internet linkage encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_kms_key_policy" "inet" {
  key_id = aws_kms_key.inet.id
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
        Principal = { Service = ["s3.amazonaws.com", "lambda.amazonaws.com"] }
        Action    = ["kms:GenerateDataKey*", "kms:Decrypt", "kms:DescribeKey"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
      }
    ]
  })
}

resource "aws_vpc" "work" {
  cidr_block           = "10.200.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "work-vpc" }
}

resource "aws_default_security_group" "work" {
  vpc_id = aws_vpc.work.id
}

resource "aws_internet_gateway" "work" {
  vpc_id = aws_vpc.work.id
}

resource "aws_subnet" "work_public" {
  vpc_id            = aws_vpc.work.id
  cidr_block        = cidrsubnet(aws_vpc.work.cidr_block, 8, 0)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "work-public" }
}

resource "aws_subnet" "work_firewall" {
  vpc_id            = aws_vpc.work.id
  cidr_block        = cidrsubnet(aws_vpc.work.cidr_block, 8, 1)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "work-firewall" }
}

resource "aws_subnet" "work_workload" {
  count             = 2
  vpc_id            = aws_vpc.work.id
  cidr_block        = cidrsubnet(aws_vpc.work.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "work-workload-${count.index}" }
}

resource "aws_eip" "work_nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "work" {
  allocation_id = aws_eip.work_nat.id
  subnet_id     = aws_subnet.work_public.id
  depends_on    = [aws_internet_gateway.work]
}

# public: 인터넷으로 나가고, 워크로드로 돌아오는 응답은 방화벽을 거친다
resource "aws_route_table" "work_public" {
  vpc_id = aws_vpc.work.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.work.id
  }
}

resource "aws_route" "work_public_return" {
  count                  = 2
  route_table_id         = aws_route_table.work_public.id
  destination_cidr_block = aws_subnet.work_workload[count.index].cidr_block
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "work_public" {
  subnet_id      = aws_subnet.work_public.id
  route_table_id = aws_route_table.work_public.id
}

# firewall: 검사를 통과한 트래픽은 NAT로
resource "aws_route_table" "work_firewall" {
  vpc_id = aws_vpc.work.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.work.id
  }
}

resource "aws_route_table_association" "work_firewall" {
  subnet_id      = aws_subnet.work_firewall.id
  route_table_id = aws_route_table.work_firewall.id
}

# workload: 모든 외부 트래픽은 방화벽 엔드포인트로
resource "aws_route_table" "work_workload" {
  vpc_id = aws_vpc.work.id
}

resource "aws_route" "work_workload_default" {
  route_table_id         = aws_route_table.work_workload.id
  destination_cidr_block = "0.0.0.0/0"
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "work_workload" {
  count          = 2
  subnet_id      = aws_subnet.work_workload[count.index].id
  route_table_id = aws_route_table.work_workload.id
}

resource "aws_networkfirewall_rule_group" "fw_domains" {
  name     = "fw-domain-allow"
  type     = "STATEFUL"
  capacity = 100

  rule_group {
    stateful_rule_options {
      rule_order = "STRICT_ORDER"
    }
    rules_source {
      rules_source_list {
        generated_rules_type = "ALLOWLIST"
        target_types         = ["TLS_SNI", "HTTP_HOST"]
        targets              = [".go.kr", ".gov.kr"]
      }
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.inet.arn
  }
}

resource "aws_networkfirewall_firewall_policy" "fw" {
  name = "fw-policy"

  firewall_policy {
    stateless_default_actions          = ["aws:forward_to_sfe"]
    stateless_fragment_default_actions = ["aws:forward_to_sfe"]
    stateful_default_actions = ["aws:drop_established", "aws:alert_established"]
    stateful_engine_options {
      rule_order = "STRICT_ORDER"
    }
    stateful_rule_group_reference {
      priority     = 1
      resource_arn = aws_networkfirewall_rule_group.fw_domains.arn
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.inet.arn
  }
}

resource "aws_networkfirewall_firewall" "fw" {
  name                = "fw-fw"
  firewall_policy_arn = aws_networkfirewall_firewall_policy.fw.arn
  vpc_id              = aws_vpc.work.id
  delete_protection   = true

  subnet_mapping {
    subnet_id = aws_subnet.work_firewall.id
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.inet.arn
  }
}

resource "aws_cloudwatch_log_group" "fw_fw" {
  name              = "/network-firewall/fw"
  retention_in_days = 365
}

resource "aws_networkfirewall_logging_configuration" "fw" {
  firewall_arn = aws_networkfirewall_firewall.fw.arn
  logging_configuration {
    log_destination_config {
      log_type             = "ALERT"
      log_destination_type = "CloudWatchLogs"
      log_destination = {
        logGroup = aws_cloudwatch_log_group.fw_fw.name
      }
    }
  }
}

locals {
  fw_endpoint_id = one([for s in aws_networkfirewall_firewall.fw.firewall_status[0].sync_states : s.attachment[0].endpoint_id])
}

resource "aws_vpc_endpoint" "work_s3" {
  vpc_id            = aws_vpc.work.id
  service_name      = "com.amazonaws.ap-northeast-2.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.work_workload.id]
}

resource "aws_s3_bucket" "quarantine" {
  bucket = "inet-quarantine-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "quarantine" {
  bucket = aws_s3_bucket.quarantine.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.inet.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "quarantine" {
  bucket                  = aws_s3_bucket.quarantine.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "quarantine" {
  bucket = aws_s3_bucket.quarantine.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket" "clean" {
  bucket = "inet-clean-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "clean" {
  bucket = aws_s3_bucket.clean.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.inet.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "clean" {
  bucket                  = aws_s3_bucket.clean.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "clean" {
  bucket = aws_s3_bucket.clean.id
  versioning_configuration {
    status = "Enabled"
  }
}

data "aws_iam_policy_document" "reinspect_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "reinspect" {
  name               = "reinspect-role"
  assume_role_policy = data.aws_iam_policy_document.reinspect_assume.json
}

resource "aws_iam_role_policy_attachment" "reinspect_vpc" {
  role       = aws_iam_role.reinspect.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy_attachment" "reinspect_xray" {
  role       = aws_iam_role.reinspect.name
  policy_arn = "arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

resource "aws_iam_role_policy" "reinspect" {
  name = "reinspect-access"
  role = aws_iam_role.reinspect.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.quarantine.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = "${aws_s3_bucket.clean.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = aws_kms_key.inet.arn
      },
      {
        Effect   = "Allow"
        Action   = ["sqs:SendMessage"]
        Resource = aws_sqs_queue.reinspect_dlq.arn
      }
    ]
  })
}

resource "aws_security_group" "reinspect_fn" {
  name        = "reinspect-fn-sg"
  description = "reinspect inspector Lambda"
  vpc_id      = aws_vpc.work.id
  egress {
    description     = "HTTPS to S3 endpoint"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = ["0.0.0.0/0"]
  }
}

resource "aws_sqs_queue" "reinspect_dlq" {
  name              = "reinspect-dlq"
  kms_master_key_id = aws_kms_key.inet.arn
}

resource "aws_signer_signing_profile" "reinspect" {
  platform_id = "AWSLambda-SHA384-ECDSA"
  name_prefix = "reinspect"
}

resource "aws_lambda_code_signing_config" "reinspect" {
  allowed_publishers {
    signing_profile_version_arns = [aws_signer_signing_profile.reinspect.version_arn]
  }
  policies {
    untrusted_artifact_on_deployment = "Enforce"
  }
}

resource "aws_lambda_function" "reinspect" {
  function_name                  = "reinspect"
  role                           = aws_iam_role.reinspect.arn
  runtime                        = "python3.12"
  handler                        = "lambda_function.lambda_handler"
  filename                       = "lambda.zip"
  source_code_hash               = filebase64sha256("lambda.zip")
  timeout                        = 60
  reserved_concurrent_executions = 10
  kms_key_arn                    = aws_kms_key.inet.arn
  code_signing_config_arn        = aws_lambda_code_signing_config.reinspect.arn
  environment {
    variables = { DEST_BUCKET = aws_s3_bucket.clean.bucket }
  }

  vpc_config {
    subnet_ids         = aws_subnet.work_workload[*].id
    security_group_ids = [aws_security_group.reinspect_fn.id]
  }

  dead_letter_config {
    target_arn = aws_sqs_queue.reinspect_dlq.arn
  }

  tracing_config {
    mode = "Active"
  }
}

resource "aws_lambda_permission" "reinspect" {
  statement_id   = "AllowS3Invoke"
  action         = "lambda:InvokeFunction"
  function_name  = aws_lambda_function.reinspect.function_name
  principal      = "s3.amazonaws.com"
  source_arn     = aws_s3_bucket.quarantine.arn
  source_account = data.aws_caller_identity.current.account_id
}

resource "aws_s3_bucket_notification" "quarantine" {
  bucket = aws_s3_bucket.quarantine.id

  lambda_function {
    lambda_function_arn = aws_lambda_function.reinspect.arn
    events              = ["s3:ObjectCreated:*"]
  }

  depends_on = [aws_lambda_permission.reinspect]
}
