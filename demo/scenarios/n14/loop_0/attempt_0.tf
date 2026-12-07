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

resource "aws_kms_key" "fin" {
  description             = "Financial landing zone CMK"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_kms_key_policy" "fin" {
  key_id = aws_kms_key.fin.id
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

resource "aws_ec2_transit_gateway" "fin" {
  description                     = "fin transit gateway"
  amazon_side_asn                 = 64614
  auto_accept_shared_attachments  = "disable"
  default_route_table_association = "disable"
  default_route_table_propagation = "disable"
  dns_support                     = "enable"
  tags                            = { Name = "fin-tgw" }
}

resource "aws_vpc" "insp" {
  cidr_block = "10.140.0.0/16"
  tags       = { Name = "insp-vpc" }
}

resource "aws_default_security_group" "insp" {
  vpc_id = aws_vpc.insp.id
}

resource "aws_subnet" "insp_tgw" {
  vpc_id            = aws_vpc.insp.id
  cidr_block        = cidrsubnet(aws_vpc.insp.cidr_block, 8, 0)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "insp-tgw-attach" }
}

resource "aws_subnet" "insp_fw" {
  vpc_id            = aws_vpc.insp.id
  cidr_block        = cidrsubnet(aws_vpc.insp.cidr_block, 8, 1)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "insp-firewall" }
}

resource "aws_route_table" "insp_tgw" {
  vpc_id = aws_vpc.insp.id
}

resource "aws_route" "insp_tgw_to_fw" {
  route_table_id         = aws_route_table.insp_tgw.id
  destination_cidr_block = "0.0.0.0/0"
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "insp_tgw" {
  subnet_id      = aws_subnet.insp_tgw.id
  route_table_id = aws_route_table.insp_tgw.id
}

resource "aws_route_table" "insp_fw" {
  vpc_id = aws_vpc.insp.id
}

resource "aws_route" "insp_fw_to_tgw" {
  route_table_id         = aws_route_table.insp_fw.id
  destination_cidr_block = "10.0.0.0/8"
  transit_gateway_id     = aws_ec2_transit_gateway.fin.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.insp]
}

resource "aws_route_table_association" "insp_fw" {
  subnet_id      = aws_subnet.insp_fw.id
  route_table_id = aws_route_table.insp_fw.id
}

resource "aws_ec2_transit_gateway_vpc_attachment" "insp" {
  transit_gateway_id                              = aws_ec2_transit_gateway.fin.id
  vpc_id                                          = aws_vpc.insp.id
  subnet_ids                                      = [aws_subnet.insp_tgw.id]
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  appliance_mode_support                          = "enable"
  tags                                            = { Name = "insp" }
}

resource "aws_internet_gateway" "insp" {
  vpc_id = aws_vpc.insp.id
}

resource "aws_subnet" "insp_public" {
  vpc_id            = aws_vpc.insp.id
  cidr_block        = cidrsubnet(aws_vpc.insp.cidr_block, 8, 2)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "insp-public" }
}

resource "aws_eip" "insp_nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "insp" {
  allocation_id = aws_eip.insp_nat.id
  subnet_id     = aws_subnet.insp_public.id
  depends_on    = [aws_internet_gateway.insp]
}

resource "aws_route" "insp_fw_internet" {
  route_table_id         = aws_route_table.insp_fw.id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.insp.id
}

resource "aws_route_table" "insp_public" {
  vpc_id = aws_vpc.insp.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.insp.id
  }
}

resource "aws_route" "insp_public_return" {
  route_table_id         = aws_route_table.insp_public.id
  destination_cidr_block = "10.0.0.0/8"
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "insp_public" {
  subnet_id      = aws_subnet.insp_public.id
  route_table_id = aws_route_table.insp_public.id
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
        targets              = [".amazonaws.com", ".fss.or.kr"]
      }
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.fin.arn
  }
}

resource "aws_networkfirewall_rule_group" "fw_ips" {
  name     = "fw-ips"
  type     = "STATEFUL"
  capacity = 100

  rule_group {
    stateful_rule_options {
      rule_order = "STRICT_ORDER"
    }
    rules_source {
      rules_string = <<-EOT
        pass tcp 10.141.0.0/16 any -> 10.141.0.0/16 any (msg:"east-west within workload"; flow:to_server; sid:1401; rev:1;)
      EOT
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.fin.arn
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
    stateful_rule_group_reference {
      priority     = 2
      resource_arn = aws_networkfirewall_rule_group.fw_ips.arn
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.fin.arn
  }
}

resource "aws_networkfirewall_firewall" "fw" {
  name                = "fw-fw"
  firewall_policy_arn = aws_networkfirewall_firewall_policy.fw.arn
  vpc_id              = aws_vpc.insp.id
  delete_protection   = true

  subnet_mapping {
    subnet_id = aws_subnet.insp_fw.id
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.fin.arn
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

resource "aws_vpc" "wl" {
  cidr_block           = "10.141.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "wl-vpc" }
}

resource "aws_default_security_group" "wl" {
  vpc_id = aws_vpc.wl.id
}

resource "aws_subnet" "wl_private" {
  count             = 2
  vpc_id            = aws_vpc.wl.id
  cidr_block        = cidrsubnet(aws_vpc.wl.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "wl-private-${count.index}" }
}

resource "aws_route_table" "wl_private" {
  vpc_id = aws_vpc.wl.id
}

resource "aws_route_table_association" "wl_private" {
  count          = 2
  subnet_id      = aws_subnet.wl_private[count.index].id
  route_table_id = aws_route_table.wl_private.id
}

resource "aws_ec2_transit_gateway_vpc_attachment" "wl" {
  transit_gateway_id                              = aws_ec2_transit_gateway.fin.id
  vpc_id                                          = aws_vpc.wl.id
  subnet_ids                                      = aws_subnet.wl_private[*].id
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  tags                                            = { Name = "wl" }
}

resource "aws_ec2_transit_gateway_route_table" "spoke" {
  transit_gateway_id = aws_ec2_transit_gateway.fin.id
  tags               = { Name = "spoke" }
}

resource "aws_ec2_transit_gateway_route_table_association" "spoke_wl" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.wl.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.spoke.id
}

resource "aws_ec2_transit_gateway_route" "spoke_default" {
  destination_cidr_block         = "0.0.0.0/0"
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.insp.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.spoke.id
}

resource "aws_ec2_transit_gateway_route_table" "insp" {
  transit_gateway_id = aws_ec2_transit_gateway.fin.id
  tags               = { Name = "insp" }
}

resource "aws_ec2_transit_gateway_route_table_association" "insp_insp" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.insp.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.insp.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "insp_wl" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.wl.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.insp.id
}

resource "aws_route" "wl_default" {
  route_table_id         = aws_route_table.wl_private.id
  destination_cidr_block = "0.0.0.0/0"
  transit_gateway_id     = aws_ec2_transit_gateway.fin.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.wl]
}

resource "aws_s3_bucket" "fin_trail" {
  bucket              = "fin-trail-${data.aws_caller_identity.current.account_id}"
  object_lock_enabled = true
}

resource "aws_s3_bucket_object_lock_configuration" "fin_trail" {
  bucket = aws_s3_bucket.fin_trail.id
  rule {
    default_retention {
      mode = "COMPLIANCE"
      days = 365
    }
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "fin_trail" {
  bucket = aws_s3_bucket.fin_trail.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.fin.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "fin_trail" {
  bucket                  = aws_s3_bucket.fin_trail.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "fin_trail" {
  bucket = aws_s3_bucket.fin_trail.id
  versioning_configuration {
    status = "Enabled"
  }
}

data "aws_iam_policy_document" "fin_trail" {
  statement {
    sid       = "AclCheck"
    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.fin_trail.arn]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
  }
  statement {
    sid       = "Write"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.fin_trail.arn}/AWSLogs/${data.aws_caller_identity.current.account_id}/*"]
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

resource "aws_s3_bucket_policy" "fin_trail" {
  bucket = aws_s3_bucket.fin_trail.id
  policy = data.aws_iam_policy_document.fin_trail.json
}

resource "aws_sns_topic" "fin_trail" {
  name              = "fin-trail-notify"
  kms_master_key_id = aws_kms_key.fin.arn
}

resource "aws_cloudwatch_log_group" "fin_trail" {
  name              = "/cloudtrail/fin"
  retention_in_days = 365
}

data "aws_iam_policy_document" "fin_trail_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "fin_trail" {
  name               = "fin-trail-to-cwl"
  assume_role_policy = data.aws_iam_policy_document.fin_trail_assume.json
}

resource "aws_iam_role_policy" "fin_trail" {
  name = "write-logs"
  role = aws_iam_role.fin_trail.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
      Resource = "${aws_cloudwatch_log_group.fin_trail.arn}:*"
    }]
  })
}

resource "aws_cloudtrail" "fin" {
  name                          = "fin-trail"
  s3_bucket_name                = aws_s3_bucket.fin_trail.id
  kms_key_id                    = aws_kms_key.fin.arn
  is_multi_region_trail         = true
  include_global_service_events = true
  enable_log_file_validation    = true
  enable_logging                = true
  sns_topic_name                = aws_sns_topic.fin_trail.name
  cloud_watch_logs_group_arn    = "${aws_cloudwatch_log_group.fin_trail.arn}:*"
  cloud_watch_logs_role_arn     = aws_iam_role.fin_trail.arn

  depends_on = [aws_s3_bucket_policy.fin_trail]
}
