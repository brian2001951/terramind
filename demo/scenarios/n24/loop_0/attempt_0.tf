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

resource "aws_kms_key" "data" {
  description             = "Public data encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_kms_key_policy" "data" {
  key_id = aws_kms_key.data.id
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
        Principal = { Service = ["cloudtrail.amazonaws.com", "macie.amazonaws.com", "sns.amazonaws.com"] }
        Action    = ["kms:GenerateDataKey*", "kms:Decrypt", "kms:DescribeKey"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
      }
    ]
  })
}

resource "aws_vpc" "ai" {
  cidr_block           = "10.240.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "ai-vpc" }
}

resource "aws_default_security_group" "ai" {
  vpc_id = aws_vpc.ai.id
}

resource "aws_subnet" "ai_private" {
  count             = 2
  vpc_id            = aws_vpc.ai.id
  cidr_block        = cidrsubnet(aws_vpc.ai.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "ai-private-${count.index}" }
}

resource "aws_route_table" "ai_private" {
  vpc_id = aws_vpc.ai.id
}

resource "aws_route_table_association" "ai_private" {
  count          = 2
  subnet_id      = aws_subnet.ai_private[count.index].id
  route_table_id = aws_route_table.ai_private.id
}

data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }
}

resource "aws_s3_bucket" "public_data" {
  bucket = "public-data-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "public_data" {
  bucket = aws_s3_bucket.public_data.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.data.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "public_data" {
  bucket                  = aws_s3_bucket.public_data.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "public_data" {
  bucket = aws_s3_bucket.public_data.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_vpc_endpoint" "ai_s3" {
  vpc_id            = aws_vpc.ai.id
  service_name      = "com.amazonaws.ap-northeast-2.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.ai_private.id]
}

resource "aws_security_group" "app" {
  name        = "app-sg"
  description = "AI application"
  vpc_id      = aws_vpc.ai.id
  egress {
    description     = "HTTPS to VPC endpoints"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.ai.cidr_block]
  }
}

resource "aws_security_group" "vpce" {
  name        = "vpce-sg"
  description = "Bedrock and SSM endpoints"
  vpc_id      = aws_vpc.ai.id
  ingress {
    description     = "HTTPS from app"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    security_groups = [aws_security_group.app.id]
  }
}

resource "aws_vpc_endpoint" "bedrock" {
  vpc_id              = aws_vpc.ai.id
  service_name        = "com.amazonaws.ap-northeast-2.bedrock-runtime"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = aws_subnet.ai_private[*].id
  security_group_ids  = [aws_security_group.vpce.id]
  private_dns_enabled = true
}

data "aws_iam_policy_document" "app_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "app" {
  name               = "public-data-ai-app"
  assume_role_policy = data.aws_iam_policy_document.app_assume.json
}

resource "aws_iam_role_policy" "app" {
  name = "bedrock-and-data"
  role = aws_iam_role.app.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect    = "Allow"
        Action    = ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"]
        Resource  = "arn:aws:bedrock:ap-northeast-2::foundation-model/*"
        Condition = { StringEquals = { "aws:sourceVpce" = aws_vpc_endpoint.bedrock.id } }
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:ListBucket"]
        Resource = [aws_s3_bucket.public_data.arn, "${aws_s3_bucket.public_data.arn}/*"]
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt"]
        Resource = aws_kms_key.data.arn
      }
    ]
  })
}

resource "aws_iam_instance_profile" "app" {
  name = "public-data-ai-app"
  role = aws_iam_role.app.name
}

resource "aws_instance" "app" {
  ami                    = data.aws_ami.al2023.id
  instance_type          = "t3.small"
  subnet_id              = aws_subnet.ai_private[0].id
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.app.name
  ebs_optimized          = true

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    encrypted   = true
    kms_key_id  = aws_kms_key.data.arn
    volume_type = "gp3"
  }

  tags = { Name = "public-data-ai-app" }
}

resource "aws_macie2_account" "main" {
  finding_publishing_frequency = "FIFTEEN_MINUTES"
  status                       = "ENABLED"
}

resource "aws_macie2_classification_job" "public_data" {
  name       = "public-data-scan"
  job_type   = "SCHEDULED"
  depends_on = [aws_macie2_account.main]

  schedule_frequency {
    daily_schedule = true
  }

  s3_job_definition {
    bucket_definitions {
      account_id = data.aws_caller_identity.current.account_id
      buckets    = [aws_s3_bucket.public_data.bucket]
    }
  }
}

resource "aws_s3_bucket" "data_trail" {
  bucket = "data-trail-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "data_trail" {
  bucket = aws_s3_bucket.data_trail.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.data.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "data_trail" {
  bucket                  = aws_s3_bucket.data_trail.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "data_trail" {
  bucket = aws_s3_bucket.data_trail.id
  versioning_configuration {
    status = "Enabled"
  }
}

data "aws_iam_policy_document" "data_trail" {
  statement {
    sid       = "AclCheck"
    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.data_trail.arn]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
  }
  statement {
    sid       = "Write"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.data_trail.arn}/AWSLogs/${data.aws_caller_identity.current.account_id}/*"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
  }
}

resource "aws_s3_bucket_policy" "data_trail" {
  bucket = aws_s3_bucket.data_trail.id
  policy = data.aws_iam_policy_document.data_trail.json
}

resource "aws_sns_topic" "data_trail" {
  name              = "data-trail-notify"
  kms_master_key_id = aws_kms_key.data.arn
}

resource "aws_cloudwatch_log_group" "data_trail" {
  name              = "/cloudtrail/data"
  retention_in_days = 365
}

data "aws_iam_policy_document" "data_trail_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "data_trail" {
  name               = "data-trail-to-cwl"
  assume_role_policy = data.aws_iam_policy_document.data_trail_assume.json
}

resource "aws_iam_role_policy" "data_trail" {
  name = "write-logs"
  role = aws_iam_role.data_trail.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
      Resource = "${aws_cloudwatch_log_group.data_trail.arn}:*"
    }]
  })
}

resource "aws_cloudtrail" "data" {
  name                          = "data-trail"
  s3_bucket_name                = aws_s3_bucket.data_trail.id
  kms_key_id                    = aws_kms_key.data.arn
  is_multi_region_trail         = true
  include_global_service_events = true
  enable_log_file_validation    = true
  enable_logging                = true
  sns_topic_name                = aws_sns_topic.data_trail.name
  cloud_watch_logs_group_arn    = "${aws_cloudwatch_log_group.data_trail.arn}:*"
  cloud_watch_logs_role_arn     = aws_iam_role.data_trail.arn

  event_selector {
    read_write_type           = "All"
    include_management_events = true
    data_resource {
      type   = "AWS::S3::Object"
      values = ["${aws_s3_bucket.public_data.arn}/"]
    }
  }

  depends_on = [aws_s3_bucket_policy.data_trail]
}
