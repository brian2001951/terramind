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

resource "aws_kms_key" "lz" {
  description             = "Landing zone audit encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_kms_key_policy" "lz" {
  key_id = aws_kms_key.lz.id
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
        Principal = { Service = ["cloudtrail.amazonaws.com", "sns.amazonaws.com", "logs.ap-northeast-2.amazonaws.com"] }
        Action    = ["kms:GenerateDataKey*", "kms:Decrypt", "kms:DescribeKey"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
      }
    ]
  })
}

resource "aws_ec2_transit_gateway" "lz" {
  description                     = "lz transit gateway"
  amazon_side_asn                 = 64610
  auto_accept_shared_attachments  = "disable"
  default_route_table_association = "disable"
  default_route_table_propagation = "disable"
  dns_support                     = "enable"
  tags                            = { Name = "lz-tgw" }
}

resource "aws_vpc" "shared" {
  cidr_block           = "10.100.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "shared-vpc" }
}

resource "aws_default_security_group" "shared" {
  vpc_id = aws_vpc.shared.id
}

resource "aws_subnet" "shared_private" {
  count             = 2
  vpc_id            = aws_vpc.shared.id
  cidr_block        = cidrsubnet(aws_vpc.shared.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "shared-private-${count.index}" }
}

resource "aws_route_table" "shared_private" {
  vpc_id = aws_vpc.shared.id
}

resource "aws_route_table_association" "shared_private" {
  count          = 2
  subnet_id      = aws_subnet.shared_private[count.index].id
  route_table_id = aws_route_table.shared_private.id
}

resource "aws_vpc" "egress" {
  cidr_block           = "10.101.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "egress-vpc" }
}

resource "aws_default_security_group" "egress" {
  vpc_id = aws_vpc.egress.id
}

resource "aws_internet_gateway" "egress" {
  vpc_id = aws_vpc.egress.id
}

resource "aws_subnet" "egress_public" {
  count             = 2
  vpc_id            = aws_vpc.egress.id
  cidr_block        = cidrsubnet(aws_vpc.egress.cidr_block, 8, count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "egress-public-${count.index}" }
}

resource "aws_route_table" "egress_public" {
  vpc_id = aws_vpc.egress.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.egress.id
  }
}

resource "aws_route_table_association" "egress_public" {
  count          = 2
  subnet_id      = aws_subnet.egress_public[count.index].id
  route_table_id = aws_route_table.egress_public.id
}

resource "aws_eip" "egress_nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "egress" {
  allocation_id = aws_eip.egress_nat.id
  subnet_id     = aws_subnet.egress_public[0].id
  depends_on    = [aws_internet_gateway.egress]
}

resource "aws_subnet" "egress_private" {
  count             = 2
  vpc_id            = aws_vpc.egress.id
  cidr_block        = cidrsubnet(aws_vpc.egress.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "egress-private-${count.index}" }
}

resource "aws_route_table" "egress_private" {
  vpc_id = aws_vpc.egress.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.egress.id
  }
}

resource "aws_route_table_association" "egress_private" {
  count          = 2
  subnet_id      = aws_subnet.egress_private[count.index].id
  route_table_id = aws_route_table.egress_private.id
}

resource "aws_vpc" "agency_a" {
  cidr_block           = "10.110.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "agency_a-vpc" }
}

resource "aws_default_security_group" "agency_a" {
  vpc_id = aws_vpc.agency_a.id
}

resource "aws_subnet" "agency_a_private" {
  count             = 2
  vpc_id            = aws_vpc.agency_a.id
  cidr_block        = cidrsubnet(aws_vpc.agency_a.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "agency_a-private-${count.index}" }
}

resource "aws_route_table" "agency_a_private" {
  vpc_id = aws_vpc.agency_a.id
}

resource "aws_route_table_association" "agency_a_private" {
  count          = 2
  subnet_id      = aws_subnet.agency_a_private[count.index].id
  route_table_id = aws_route_table.agency_a_private.id
}

resource "aws_vpc" "agency_b" {
  cidr_block           = "10.120.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "agency_b-vpc" }
}

resource "aws_default_security_group" "agency_b" {
  vpc_id = aws_vpc.agency_b.id
}

resource "aws_subnet" "agency_b_private" {
  count             = 2
  vpc_id            = aws_vpc.agency_b.id
  cidr_block        = cidrsubnet(aws_vpc.agency_b.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "agency_b-private-${count.index}" }
}

resource "aws_route_table" "agency_b_private" {
  vpc_id = aws_vpc.agency_b.id
}

resource "aws_route_table_association" "agency_b_private" {
  count          = 2
  subnet_id      = aws_subnet.agency_b_private[count.index].id
  route_table_id = aws_route_table.agency_b_private.id
}

resource "aws_ec2_transit_gateway_vpc_attachment" "shared" {
  transit_gateway_id                              = aws_ec2_transit_gateway.lz.id
  vpc_id                                          = aws_vpc.shared.id
  subnet_ids                                      = aws_subnet.shared_private[*].id
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  tags                                            = { Name = "shared" }
}

resource "aws_ec2_transit_gateway_vpc_attachment" "egress" {
  transit_gateway_id                              = aws_ec2_transit_gateway.lz.id
  vpc_id                                          = aws_vpc.egress.id
  subnet_ids                                      = aws_subnet.egress_private[*].id
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  tags                                            = { Name = "egress" }
}

resource "aws_ec2_transit_gateway_vpc_attachment" "agency_a" {
  transit_gateway_id                              = aws_ec2_transit_gateway.lz.id
  vpc_id                                          = aws_vpc.agency_a.id
  subnet_ids                                      = aws_subnet.agency_a_private[*].id
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  tags                                            = { Name = "agency_a" }
}

resource "aws_ec2_transit_gateway_vpc_attachment" "agency_b" {
  transit_gateway_id                              = aws_ec2_transit_gateway.lz.id
  vpc_id                                          = aws_vpc.agency_b.id
  subnet_ids                                      = aws_subnet.agency_b_private[*].id
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  tags                                            = { Name = "agency_b" }
}

resource "aws_ec2_transit_gateway_route_table" "agencies" {
  transit_gateway_id = aws_ec2_transit_gateway.lz.id
  tags               = { Name = "agencies" }
}

resource "aws_ec2_transit_gateway_route_table_association" "agencies_agency_a" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.agency_a.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.agencies.id
}

resource "aws_ec2_transit_gateway_route_table_association" "agencies_agency_b" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.agency_b.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.agencies.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "agencies_shared" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.shared.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.agencies.id
}

resource "aws_ec2_transit_gateway_route" "agencies_default" {
  destination_cidr_block         = "0.0.0.0/0"
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.egress.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.agencies.id
}

resource "aws_ec2_transit_gateway_route_table" "core" {
  transit_gateway_id = aws_ec2_transit_gateway.lz.id
  tags               = { Name = "core" }
}

resource "aws_ec2_transit_gateway_route_table_association" "core_shared" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.shared.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.core.id
}

resource "aws_ec2_transit_gateway_route_table_association" "core_egress" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.egress.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.core.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "core_shared" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.shared.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.core.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "core_egress" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.egress.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.core.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "core_agency_a" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.agency_a.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.core.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "core_agency_b" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.agency_b.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.core.id
}

resource "aws_route" "shared_default" {
  route_table_id         = aws_route_table.shared_private.id
  destination_cidr_block = "0.0.0.0/0"
  transit_gateway_id     = aws_ec2_transit_gateway.lz.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.shared]
}

resource "aws_route" "agency_a_default" {
  route_table_id         = aws_route_table.agency_a_private.id
  destination_cidr_block = "0.0.0.0/0"
  transit_gateway_id     = aws_ec2_transit_gateway.lz.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.agency_a]
}

resource "aws_route" "agency_b_default" {
  route_table_id         = aws_route_table.agency_b_private.id
  destination_cidr_block = "0.0.0.0/0"
  transit_gateway_id     = aws_ec2_transit_gateway.lz.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.agency_b]
}

resource "aws_route" "egress_return" {
  route_table_id         = aws_route_table.egress_public.id
  destination_cidr_block = "10.0.0.0/8"
  transit_gateway_id     = aws_ec2_transit_gateway.lz.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.egress]
}

resource "aws_cloudwatch_log_group" "shared_flow" {
  name              = "/vpc/shared/flow-logs"
  retention_in_days = 365
}

data "aws_iam_policy_document" "shared_flow_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["vpc-flow-logs.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "shared_flow" {
  name               = "shared-flow-logs"
  assume_role_policy = data.aws_iam_policy_document.shared_flow_assume.json
}

resource "aws_iam_role_policy" "shared_flow" {
  name = "write"
  role = aws_iam_role.shared_flow.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
      Resource = "${aws_cloudwatch_log_group.shared_flow.arn}:*"
    }]
  })
}

resource "aws_flow_log" "shared" {
  vpc_id          = aws_vpc.shared.id
  traffic_type    = "ALL"
  log_destination = aws_cloudwatch_log_group.shared_flow.arn
  iam_role_arn    = aws_iam_role.shared_flow.arn
}

resource "aws_cloudwatch_log_group" "egress_flow" {
  name              = "/vpc/egress/flow-logs"
  retention_in_days = 365
}

data "aws_iam_policy_document" "egress_flow_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["vpc-flow-logs.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "egress_flow" {
  name               = "egress-flow-logs"
  assume_role_policy = data.aws_iam_policy_document.egress_flow_assume.json
}

resource "aws_iam_role_policy" "egress_flow" {
  name = "write"
  role = aws_iam_role.egress_flow.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
      Resource = "${aws_cloudwatch_log_group.egress_flow.arn}:*"
    }]
  })
}

resource "aws_flow_log" "egress" {
  vpc_id          = aws_vpc.egress.id
  traffic_type    = "ALL"
  log_destination = aws_cloudwatch_log_group.egress_flow.arn
  iam_role_arn    = aws_iam_role.egress_flow.arn
}

resource "aws_cloudwatch_log_group" "agency_a_flow" {
  name              = "/vpc/agency_a/flow-logs"
  retention_in_days = 365
}

data "aws_iam_policy_document" "agency_a_flow_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["vpc-flow-logs.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "agency_a_flow" {
  name               = "agency-a-flow-logs"
  assume_role_policy = data.aws_iam_policy_document.agency_a_flow_assume.json
}

resource "aws_iam_role_policy" "agency_a_flow" {
  name = "write"
  role = aws_iam_role.agency_a_flow.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
      Resource = "${aws_cloudwatch_log_group.agency_a_flow.arn}:*"
    }]
  })
}

resource "aws_flow_log" "agency_a" {
  vpc_id          = aws_vpc.agency_a.id
  traffic_type    = "ALL"
  log_destination = aws_cloudwatch_log_group.agency_a_flow.arn
  iam_role_arn    = aws_iam_role.agency_a_flow.arn
}

resource "aws_cloudwatch_log_group" "agency_b_flow" {
  name              = "/vpc/agency_b/flow-logs"
  retention_in_days = 365
}

data "aws_iam_policy_document" "agency_b_flow_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["vpc-flow-logs.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "agency_b_flow" {
  name               = "agency-b-flow-logs"
  assume_role_policy = data.aws_iam_policy_document.agency_b_flow_assume.json
}

resource "aws_iam_role_policy" "agency_b_flow" {
  name = "write"
  role = aws_iam_role.agency_b_flow.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
      Resource = "${aws_cloudwatch_log_group.agency_b_flow.arn}:*"
    }]
  })
}

resource "aws_flow_log" "agency_b" {
  vpc_id          = aws_vpc.agency_b.id
  traffic_type    = "ALL"
  log_destination = aws_cloudwatch_log_group.agency_b_flow.arn
  iam_role_arn    = aws_iam_role.agency_b_flow.arn
}

resource "aws_s3_bucket" "lz_trail" {
  bucket = "lz-trail-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "lz_trail" {
  bucket = aws_s3_bucket.lz_trail.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.lz.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "lz_trail" {
  bucket                  = aws_s3_bucket.lz_trail.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "lz_trail" {
  bucket = aws_s3_bucket.lz_trail.id
  versioning_configuration {
    status = "Enabled"
  }
}

data "aws_iam_policy_document" "lz_trail" {
  statement {
    sid       = "AclCheck"
    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.lz_trail.arn]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
  }
  statement {
    sid       = "Write"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.lz_trail.arn}/AWSLogs/${data.aws_caller_identity.current.account_id}/*"]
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

resource "aws_s3_bucket_policy" "lz_trail" {
  bucket = aws_s3_bucket.lz_trail.id
  policy = data.aws_iam_policy_document.lz_trail.json
}

resource "aws_sns_topic" "lz_trail" {
  name              = "lz-trail-notify"
  kms_master_key_id = aws_kms_key.lz.arn
}

resource "aws_cloudwatch_log_group" "lz_trail" {
  name              = "/cloudtrail/lz"
  retention_in_days = 365
}

data "aws_iam_policy_document" "lz_trail_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "lz_trail" {
  name               = "lz-trail-to-cwl"
  assume_role_policy = data.aws_iam_policy_document.lz_trail_assume.json
}

resource "aws_iam_role_policy" "lz_trail" {
  name = "write-logs"
  role = aws_iam_role.lz_trail.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
      Resource = "${aws_cloudwatch_log_group.lz_trail.arn}:*"
    }]
  })
}

resource "aws_cloudtrail" "lz" {
  name                          = "lz-trail"
  s3_bucket_name                = aws_s3_bucket.lz_trail.id
  kms_key_id                    = aws_kms_key.lz.arn
  is_multi_region_trail         = true
  include_global_service_events = true
  enable_log_file_validation    = true
  enable_logging                = true
  sns_topic_name                = aws_sns_topic.lz_trail.name
  cloud_watch_logs_group_arn    = "${aws_cloudwatch_log_group.lz_trail.arn}:*"
  cloud_watch_logs_role_arn     = aws_iam_role.lz_trail.arn

  depends_on = [aws_s3_bucket_policy.lz_trail]
}
