terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "aws" {
  region = "ap-northeast-2"
}

data "aws_caller_identity" "current" {}

resource "aws_kms_key" "doc" {
  description             = "Document zone encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_kms_key_policy" "doc" {
  key_id = aws_kms_key.doc.id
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

data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }
}

variable "acm_certificate_arn" {
  description = "ACM certificate ARN for the internal document ALB"
  type        = string
}

variable "workspace_users" {
  description = "AD user names that receive a WorkSpace"
  type        = list(string)
  default     = ["approver1", "approver2"]
}

resource "aws_vpc" "doc" {
  cidr_block           = "10.36.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "doc-vpc" }
}

resource "aws_default_security_group" "doc" {
  vpc_id = aws_vpc.doc.id
}

resource "aws_subnet" "doc_private" {
  count             = 2
  vpc_id            = aws_vpc.doc.id
  cidr_block        = cidrsubnet(aws_vpc.doc.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "doc-private-${count.index}" }
}

resource "aws_subnet" "doc_app" {
  count             = 2
  vpc_id            = aws_vpc.doc.id
  cidr_block        = cidrsubnet(aws_vpc.doc.cidr_block, 8, 20 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "doc-app-${count.index}" }
}

resource "aws_route_table" "doc_private" {
  vpc_id = aws_vpc.doc.id
}

resource "aws_route_table_association" "doc_private" {
  count          = 2
  subnet_id      = aws_subnet.doc_private[count.index].id
  route_table_id = aws_route_table.doc_private.id
}

resource "aws_route_table_association" "doc_app" {
  count          = 2
  subnet_id      = aws_subnet.doc_app[count.index].id
  route_table_id = aws_route_table.doc_private.id
}

resource "aws_security_group" "alb" {
  name        = "alb-sg"
  description = "WorkSpaces and VPN to internal document ALB"
  vpc_id      = aws_vpc.doc.id
  ingress {
    description     = "HTTPS from desktops and VPN"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.doc.cidr_block]
  }
  egress {
    description     = "HTTPS to document server"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.doc.cidr_block]
  }
}

resource "aws_security_group" "docsrv" {
  name        = "docsrv-sg"
  description = "Document server"
  vpc_id      = aws_vpc.doc.id
  ingress {
    description     = "HTTPS from internal ALB"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }
  egress {
    description     = "HTTPS to VPC services"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.doc.cidr_block]
  }
}

resource "aws_security_group" "vpn" {
  name        = "vpn-sg"
  description = "Client VPN ENIs"
  vpc_id      = aws_vpc.doc.id
  egress {
    description     = "HTTPS to internal ALB"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.doc.cidr_block]
  }
}

data "aws_elb_service_account" "main" {}

resource "aws_s3_bucket" "doc_logs" {
  bucket = "doc-alb-logs-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "doc_logs" {
  bucket = aws_s3_bucket.doc_logs.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "doc_logs" {
  bucket                  = aws_s3_bucket.doc_logs.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "doc_logs" {
  bucket = aws_s3_bucket.doc_logs.id
  versioning_configuration {
    status = "Enabled"
  }
}

data "aws_iam_policy_document" "doc_logs" {
  statement {
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.doc_logs.arn}/*"]
    principals {
      type        = "AWS"
      identifiers = [data.aws_elb_service_account.main.arn]
    }
  }
}

resource "aws_s3_bucket_policy" "doc_logs" {
  bucket = aws_s3_bucket.doc_logs.id
  policy = data.aws_iam_policy_document.doc_logs.json
}

resource "aws_lb" "doc" {
  name                       = "doc-alb"
  load_balancer_type         = "application"
  internal                   = true
  security_groups            = [aws_security_group.alb.id]
  subnets                    = aws_subnet.doc_app[*].id
  drop_invalid_header_fields = true
  enable_deletion_protection = true

  access_logs {
    bucket  = aws_s3_bucket.doc_logs.id
    enabled = true
  }
}

resource "aws_lb_target_group" "doc" {
  name     = "doc-tg"
  port     = 443
  protocol = "HTTPS"
  vpc_id   = aws_vpc.doc.id

  health_check {
    path     = "/"
    protocol = "HTTPS"
    matcher  = "200"
  }
}

resource "aws_lb_listener" "doc" {
  load_balancer_arn = aws_lb.doc.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.acm_certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.doc.arn
  }
}

resource "aws_wafv2_web_acl" "doc" {
  name  = "doc-waf"
  scope = "REGIONAL"

  default_action {
    allow {}
  }

  rule {
    name     = "AWSManagedRulesCommonRuleSet"
    priority = 1
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesCommonRuleSet"
        vendor_name = "AWS"
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "AWSManagedRulesCommonRuleSet"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "AWSManagedRulesKnownBadInputsRuleSet"
    priority = 2
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesKnownBadInputsRuleSet"
        vendor_name = "AWS"
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "AWSManagedRulesKnownBadInputsRuleSet"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "AWSManagedRulesAnonymousIpList"
    priority = 3
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesAnonymousIpList"
        vendor_name = "AWS"
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "AWSManagedRulesAnonymousIpList"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "doc-waf"
    sampled_requests_enabled   = true
  }
}

resource "aws_cloudwatch_log_group" "doc_waf" {
  name              = "aws-waf-logs-doc"
  retention_in_days = 365
}

resource "aws_wafv2_web_acl_logging_configuration" "doc" {
  resource_arn            = aws_wafv2_web_acl.doc.arn
  log_destination_configs = [aws_cloudwatch_log_group.doc_waf.arn]
}

resource "aws_wafv2_web_acl_association" "doc" {
  resource_arn = aws_lb.doc.arn
  web_acl_arn  = aws_wafv2_web_acl.doc.arn
}

resource "aws_instance" "docsrv" {
  ami                    = data.aws_ami.al2023.id
  instance_type          = "m6i.large"
  subnet_id              = aws_subnet.doc_app[0].id
  vpc_security_group_ids = [aws_security_group.docsrv.id]
  ebs_optimized          = true

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    encrypted   = true
    kms_key_id  = aws_kms_key.doc.arn
    volume_type = "gp3"
  }

  tags = { Name = "document-server" }
}

resource "aws_lb_target_group_attachment" "docsrv" {
  target_group_arn = aws_lb_target_group.doc.arn
  target_id        = aws_instance.docsrv.id
  port             = 443
}

resource "random_password" "doc_ad" {
  length           = 24
  special          = true
  override_special = "!#%*-_"
}

resource "aws_directory_service_directory" "doc" {
  name     = "corp.doc.internal"
  password = random_password.doc_ad.result
  edition  = "Standard"
  type     = "MicrosoftAD"

  vpc_settings {
    vpc_id     = aws_vpc.doc.id
    subnet_ids = aws_subnet.doc_private[*].id
  }
}

resource "aws_workspaces_directory" "doc" {
  directory_id = aws_directory_service_directory.doc.id
  subnet_ids   = aws_subnet.doc_private[*].id

  self_service_permissions {
    change_compute_type  = false
    increase_volume_size = false
    rebuild_workspace    = false
    restart_workspace    = true
    switch_running_mode  = false
  }

  workspace_access_properties {
    device_type_osx        = "ALLOW"
    device_type_windows    = "ALLOW"
    device_type_web        = "DENY"
    device_type_ios        = "DENY"
    device_type_android    = "DENY"
    device_type_linux      = "DENY"
    device_type_chromeos   = "DENY"
    device_type_zeroclient = "DENY"
  }

  workspace_creation_properties {
    enable_internet_access              = false
    enable_maintenance_mode             = true
    user_enabled_as_local_administrator = false
  }
}

data "aws_workspaces_bundle" "doc" {
  owner = "AMAZON"
  name  = "Standard with Windows 10 (Server 2022 based) (WSP)"
}

resource "aws_workspaces_workspace" "doc" {
  for_each     = toset(var.workspace_users)
  directory_id = aws_workspaces_directory.doc.id
  bundle_id    = data.aws_workspaces_bundle.doc.id
  user_name    = each.value

  root_volume_encryption_enabled = true
  user_volume_encryption_enabled = true
  volume_encryption_key          = aws_kms_key.doc.arn

  workspace_properties {
    running_mode                              = "AUTO_STOP"
    running_mode_auto_stop_timeout_in_minutes = 60
  }
}

variable "vpn_server_certificate_arn" {
  description = "ACM certificate ARN for the Client VPN server"
  type        = string
}

variable "vpn_client_root_certificate_arn" {
  description = "ACM certificate ARN of the client root CA"
  type        = string
}

resource "aws_cloudwatch_log_group" "doc_vpn" {
  name              = "/client-vpn/doc"
  retention_in_days = 365
}

resource "aws_cloudwatch_log_stream" "doc_vpn" {
  name           = "connections"
  log_group_name = aws_cloudwatch_log_group.doc_vpn.name
}

resource "aws_ec2_client_vpn_endpoint" "doc" {
  description            = "doc client vpn"
  server_certificate_arn = var.vpn_server_certificate_arn
  client_cidr_block      = "172.36.0.0/22"
  vpc_id                 = aws_vpc.doc.id
  security_group_ids     = [aws_security_group.vpn.id]
  split_tunnel           = true
  session_timeout_hours  = 8

  authentication_options {
    type                       = "certificate-authentication"
    root_certificate_chain_arn = var.vpn_client_root_certificate_arn
  }

  connection_log_options {
    enabled               = true
    cloudwatch_log_group  = aws_cloudwatch_log_group.doc_vpn.name
    cloudwatch_log_stream = aws_cloudwatch_log_stream.doc_vpn.name
  }
}

resource "aws_ec2_client_vpn_network_association" "doc" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.doc.id
  subnet_id              = aws_subnet.doc_private[0].id
}

resource "aws_ec2_client_vpn_authorization_rule" "doc" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.doc.id
  target_network_cidr    = aws_vpc.doc.cidr_block
  authorize_all_groups   = true
}

resource "aws_s3_bucket" "doc_trail" {
  bucket = "doc-trail-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "doc_trail" {
  bucket = aws_s3_bucket.doc_trail.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.doc.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "doc_trail" {
  bucket                  = aws_s3_bucket.doc_trail.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "doc_trail" {
  bucket = aws_s3_bucket.doc_trail.id
  versioning_configuration {
    status = "Enabled"
  }
}

data "aws_iam_policy_document" "doc_trail" {
  statement {
    sid       = "AclCheck"
    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.doc_trail.arn]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
  }
  statement {
    sid       = "Write"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.doc_trail.arn}/AWSLogs/${data.aws_caller_identity.current.account_id}/*"]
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

resource "aws_s3_bucket_policy" "doc_trail" {
  bucket = aws_s3_bucket.doc_trail.id
  policy = data.aws_iam_policy_document.doc_trail.json
}

resource "aws_sns_topic" "doc_trail" {
  name              = "doc-trail-notify"
  kms_master_key_id = aws_kms_key.doc.arn
}

resource "aws_cloudwatch_log_group" "doc_trail" {
  name              = "/cloudtrail/doc"
  retention_in_days = 365
}

data "aws_iam_policy_document" "doc_trail_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "doc_trail" {
  name               = "doc-trail-to-cwl"
  assume_role_policy = data.aws_iam_policy_document.doc_trail_assume.json
}

resource "aws_iam_role_policy" "doc_trail" {
  name = "write-logs"
  role = aws_iam_role.doc_trail.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
      Resource = "${aws_cloudwatch_log_group.doc_trail.arn}:*"
    }]
  })
}

resource "aws_cloudtrail" "doc" {
  name                          = "doc-trail"
  s3_bucket_name                = aws_s3_bucket.doc_trail.id
  kms_key_id                    = aws_kms_key.doc.arn
  is_multi_region_trail         = true
  include_global_service_events = true
  enable_log_file_validation    = true
  enable_logging                = true
  sns_topic_name                = aws_sns_topic.doc_trail.name
  cloud_watch_logs_group_arn    = "${aws_cloudwatch_log_group.doc_trail.arn}:*"
  cloud_watch_logs_role_arn     = aws_iam_role.doc_trail.arn

  depends_on = [aws_s3_bucket_policy.doc_trail]
}
