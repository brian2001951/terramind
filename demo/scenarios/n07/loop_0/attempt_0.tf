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

resource "aws_kms_key" "research" {
  description             = "Research firewall and transfer encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_kms_key_policy" "research" {
  key_id = aws_kms_key.research.id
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

resource "aws_vpc" "lab" {
  cidr_block           = "10.60.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "lab-vpc" }
}

resource "aws_default_security_group" "lab" {
  vpc_id = aws_vpc.lab.id
}

resource "aws_internet_gateway" "lab" {
  vpc_id = aws_vpc.lab.id
}

resource "aws_subnet" "lab_public" {
  vpc_id            = aws_vpc.lab.id
  cidr_block        = cidrsubnet(aws_vpc.lab.cidr_block, 8, 0)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "lab-public" }
}

resource "aws_subnet" "lab_firewall" {
  vpc_id            = aws_vpc.lab.id
  cidr_block        = cidrsubnet(aws_vpc.lab.cidr_block, 8, 1)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "lab-firewall" }
}

resource "aws_subnet" "lab_workload" {
  count             = 2
  vpc_id            = aws_vpc.lab.id
  cidr_block        = cidrsubnet(aws_vpc.lab.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "lab-workload-${count.index}" }
}

resource "aws_eip" "lab_nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "lab" {
  allocation_id = aws_eip.lab_nat.id
  subnet_id     = aws_subnet.lab_public.id
  depends_on    = [aws_internet_gateway.lab]
}

# public: 인터넷으로 나가고, 워크로드로 돌아오는 응답은 방화벽을 거친다
resource "aws_route_table" "lab_public" {
  vpc_id = aws_vpc.lab.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.lab.id
  }
}

resource "aws_route" "lab_public_return" {
  count                  = 2
  route_table_id         = aws_route_table.lab_public.id
  destination_cidr_block = aws_subnet.lab_workload[count.index].cidr_block
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "lab_public" {
  subnet_id      = aws_subnet.lab_public.id
  route_table_id = aws_route_table.lab_public.id
}

# firewall: 검사를 통과한 트래픽은 NAT로
resource "aws_route_table" "lab_firewall" {
  vpc_id = aws_vpc.lab.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.lab.id
  }
}

resource "aws_route_table_association" "lab_firewall" {
  subnet_id      = aws_subnet.lab_firewall.id
  route_table_id = aws_route_table.lab_firewall.id
}

# workload: 모든 외부 트래픽은 방화벽 엔드포인트로
resource "aws_route_table" "lab_workload" {
  vpc_id = aws_vpc.lab.id
}

resource "aws_route" "lab_workload_default" {
  route_table_id         = aws_route_table.lab_workload.id
  destination_cidr_block = "0.0.0.0/0"
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "lab_workload" {
  count          = 2
  subnet_id      = aws_subnet.lab_workload[count.index].id
  route_table_id = aws_route_table.lab_workload.id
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
        targets              = ["github.com", "pypi.org", "files.pythonhosted.org", "arxiv.org"]
      }
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.research.arn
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
    key_id = aws_kms_key.research.arn
  }
}

resource "aws_networkfirewall_firewall" "fw" {
  name                = "fw-fw"
  firewall_policy_arn = aws_networkfirewall_firewall_policy.fw.arn
  vpc_id              = aws_vpc.lab.id
  delete_protection   = true

  subnet_mapping {
    subnet_id = aws_subnet.lab_firewall.id
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.research.arn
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

resource "aws_vpc_endpoint" "lab_s3" {
  vpc_id            = aws_vpc.lab.id
  service_name      = "com.amazonaws.ap-northeast-2.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.lab_workload.id]
}

resource "aws_s3_bucket" "outbox" {
  bucket = "research-outbox-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "outbox" {
  bucket = aws_s3_bucket.outbox.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.research.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "outbox" {
  bucket                  = aws_s3_bucket.outbox.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "outbox" {
  bucket = aws_s3_bucket.outbox.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket" "released" {
  bucket = "research-released-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "released" {
  bucket = aws_s3_bucket.released.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.research.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "released" {
  bucket                  = aws_s3_bucket.released.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "released" {
  bucket = aws_s3_bucket.released.id
  versioning_configuration {
    status = "Enabled"
  }
}

data "aws_iam_policy_document" "scanner_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "scanner" {
  name               = "scanner-role"
  assume_role_policy = data.aws_iam_policy_document.scanner_assume.json
}

resource "aws_iam_role_policy_attachment" "scanner_vpc" {
  role       = aws_iam_role.scanner.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy_attachment" "scanner_xray" {
  role       = aws_iam_role.scanner.name
  policy_arn = "arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

resource "aws_iam_role_policy" "scanner" {
  name = "scanner-access"
  role = aws_iam_role.scanner.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:DeleteObject"]
        Resource = "${aws_s3_bucket.outbox.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = "${aws_s3_bucket.released.arn}/*"
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = aws_kms_key.research.arn
      },
      {
        Effect   = "Allow"
        Action   = ["sqs:SendMessage"]
        Resource = aws_sqs_queue.scanner_dlq.arn
      }
    ]
  })
}

resource "aws_security_group" "scanner_fn" {
  name        = "scanner-fn-sg"
  description = "scanner inspector Lambda"
  vpc_id      = aws_vpc.lab.id
  egress {
    description     = "HTTPS to S3 endpoint"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = ["0.0.0.0/0"]
  }
}

resource "aws_sqs_queue" "scanner_dlq" {
  name              = "scanner-dlq"
  kms_master_key_id = aws_kms_key.research.arn
}

resource "aws_signer_signing_profile" "scanner" {
  platform_id = "AWSLambda-SHA384-ECDSA"
  name_prefix = "scanner"
}

resource "aws_lambda_code_signing_config" "scanner" {
  allowed_publishers {
    signing_profile_version_arns = [aws_signer_signing_profile.scanner.version_arn]
  }
  policies {
    untrusted_artifact_on_deployment = "Enforce"
  }
}

resource "aws_lambda_function" "scanner" {
  function_name                  = "scanner"
  role                           = aws_iam_role.scanner.arn
  runtime                        = "python3.12"
  handler                        = "lambda_function.lambda_handler"
  filename                       = "lambda.zip"
  source_code_hash               = filebase64sha256("lambda.zip")
  timeout                        = 60
  reserved_concurrent_executions = 10
  kms_key_arn                    = aws_kms_key.research.arn
  code_signing_config_arn        = aws_lambda_code_signing_config.scanner.arn
  environment {
    variables = { DEST_BUCKET = aws_s3_bucket.released.bucket }
  }

  vpc_config {
    subnet_ids         = aws_subnet.lab_workload[*].id
    security_group_ids = [aws_security_group.scanner_fn.id]
  }

  dead_letter_config {
    target_arn = aws_sqs_queue.scanner_dlq.arn
  }

  tracing_config {
    mode = "Active"
  }
}

resource "aws_lambda_permission" "scanner" {
  statement_id   = "AllowS3Invoke"
  action         = "lambda:InvokeFunction"
  function_name  = aws_lambda_function.scanner.function_name
  principal      = "s3.amazonaws.com"
  source_arn     = aws_s3_bucket.outbox.arn
  source_account = data.aws_caller_identity.current.account_id
}

resource "aws_s3_bucket_notification" "outbox" {
  bucket = aws_s3_bucket.outbox.id

  lambda_function {
    lambda_function_arn = aws_lambda_function.scanner.arn
    events              = ["s3:ObjectCreated:*"]
  }

  depends_on = [aws_lambda_permission.scanner]
}
