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

provider "aws" {
  alias  = "use1"
  region = "us-east-1"
}

data "aws_caller_identity" "current" {}

variable "acm_certificate_arn" {
  description = "ACM certificate ARN for the DR ALB"
  type        = string
}

variable "zone_name" {
  description = "Public hosted zone"
  type        = string
  default     = "example.com"
}

resource "aws_route53_zone" "svc" {
  name = var.zone_name
}

resource "aws_kms_key" "svc_dnssec" {
  provider                 = aws.use1
  description              = "DNSSEC KSK for svc"
  customer_master_key_spec = "ECC_NIST_P256"
  key_usage                = "SIGN_VERIFY"
  deletion_window_in_days  = 7
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EnableRoot"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "Route53DNSSEC"
        Effect    = "Allow"
        Principal = { Service = "dnssec-route53.amazonaws.com" }
        Action    = ["kms:DescribeKey", "kms:GetPublicKey", "kms:Sign", "kms:CreateGrant"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
      }
    ]
  })
}

resource "aws_route53_key_signing_key" "svc" {
  hosted_zone_id             = aws_route53_zone.svc.id
  key_management_service_arn = aws_kms_key.svc_dnssec.arn
  name                       = "svc-ksk"
}

resource "aws_route53_hosted_zone_dnssec" "svc" {
  hosted_zone_id = aws_route53_key_signing_key.svc.hosted_zone_id
}

resource "aws_cloudwatch_log_group" "svc_dns" {
  provider          = aws.use1
  name              = "/aws/route53/svc"
  retention_in_days = 365
}

data "aws_iam_policy_document" "svc_dns_logs" {
  statement {
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["arn:aws:logs:*:*:log-group:/aws/route53/*"]
    principals {
      type        = "Service"
      identifiers = ["route53.amazonaws.com"]
    }
  }
}

resource "aws_cloudwatch_log_resource_policy" "svc_dns" {
  provider        = aws.use1
  policy_name     = "svc-route53-query-logging"
  policy_document = data.aws_iam_policy_document.svc_dns_logs.json
}

resource "aws_route53_query_log" "svc" {
  cloudwatch_log_group_arn = aws_cloudwatch_log_group.svc_dns.arn
  zone_id                  = aws_route53_zone.svc.zone_id
  depends_on               = [aws_cloudwatch_log_resource_policy.svc_dns]
}

resource "aws_vpc" "dr" {
  cidr_block           = "10.20.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "dr-vpc" }
}

resource "aws_default_security_group" "dr" {
  vpc_id = aws_vpc.dr.id
}

resource "aws_internet_gateway" "dr" {
  vpc_id = aws_vpc.dr.id
}

resource "aws_subnet" "dr_public" {
  count             = 2
  vpc_id            = aws_vpc.dr.id
  cidr_block        = cidrsubnet(aws_vpc.dr.cidr_block, 8, count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "dr-public-${count.index}" }
}

resource "aws_route_table" "dr_public" {
  vpc_id = aws_vpc.dr.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.dr.id
  }
}

resource "aws_route_table_association" "dr_public" {
  count          = 2
  subnet_id      = aws_subnet.dr_public[count.index].id
  route_table_id = aws_route_table.dr_public.id
}

resource "aws_eip" "dr_nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "dr" {
  allocation_id = aws_eip.dr_nat.id
  subnet_id     = aws_subnet.dr_public[0].id
  depends_on    = [aws_internet_gateway.dr]
}

resource "aws_subnet" "dr_private" {
  count             = 2
  vpc_id            = aws_vpc.dr.id
  cidr_block        = cidrsubnet(aws_vpc.dr.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "dr-private-${count.index}" }
}

resource "aws_route_table" "dr_private" {
  vpc_id = aws_vpc.dr.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.dr.id
  }
}

resource "aws_route_table_association" "dr_private" {
  count          = 2
  subnet_id      = aws_subnet.dr_private[count.index].id
  route_table_id = aws_route_table.dr_private.id
}

resource "aws_security_group" "alb" {
  name        = "alb-sg"
  description = "Internet to DR ALB"
  vpc_id      = aws_vpc.dr.id
  ingress {
    description     = "HTTPS from internet"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = ["0.0.0.0/0"]
  }
  egress {
    description     = "HTTPS to DR app"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.dr.cidr_block]
  }
}

resource "aws_security_group" "app" {
  name        = "app-sg"
  description = "DR app servers"
  vpc_id      = aws_vpc.dr.id
  ingress {
    description     = "HTTPS from ALB"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }
  egress {
    description     = "DB sync to on-premises"
    from_port       = 3306
    to_port         = 3306
    protocol        = "tcp"
    cidr_blocks     = ["192.168.0.0/16"]
  }
  egress {
    description     = "HTTPS updates"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = ["0.0.0.0/0"]
  }
}

data "aws_elb_service_account" "main" {}

resource "aws_s3_bucket" "dr_logs" {
  bucket = "dr-alb-logs-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "dr_logs" {
  bucket = aws_s3_bucket.dr_logs.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "dr_logs" {
  bucket                  = aws_s3_bucket.dr_logs.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "dr_logs" {
  bucket = aws_s3_bucket.dr_logs.id
  versioning_configuration {
    status = "Enabled"
  }
}

data "aws_iam_policy_document" "dr_logs" {
  statement {
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.dr_logs.arn}/*"]
    principals {
      type        = "AWS"
      identifiers = [data.aws_elb_service_account.main.arn]
    }
  }
}

resource "aws_s3_bucket_policy" "dr_logs" {
  bucket = aws_s3_bucket.dr_logs.id
  policy = data.aws_iam_policy_document.dr_logs.json
}

resource "aws_lb" "dr" {
  name                       = "dr-alb"
  load_balancer_type         = "application"
  internal                   = false
  security_groups            = [aws_security_group.alb.id]
  subnets                    = aws_subnet.dr_public[*].id
  drop_invalid_header_fields = true
  enable_deletion_protection = true

  access_logs {
    bucket  = aws_s3_bucket.dr_logs.id
    enabled = true
  }
}

resource "aws_lb_target_group" "dr" {
  name     = "dr-tg"
  port     = 443
  protocol = "HTTPS"
  vpc_id   = aws_vpc.dr.id

  health_check {
    path     = "/"
    protocol = "HTTPS"
    matcher  = "200"
  }
}

resource "aws_lb_listener" "dr" {
  load_balancer_arn = aws_lb.dr.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.acm_certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.dr.arn
  }
}

resource "aws_wafv2_web_acl" "dr" {
  name  = "dr-waf"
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
    metric_name                = "dr-waf"
    sampled_requests_enabled   = true
  }
}

resource "aws_cloudwatch_log_group" "dr_waf" {
  name              = "aws-waf-logs-dr"
  retention_in_days = 365
}

resource "aws_wafv2_web_acl_logging_configuration" "dr" {
  resource_arn            = aws_wafv2_web_acl.dr.arn
  log_destination_configs = [aws_cloudwatch_log_group.dr_waf.arn]
}

resource "aws_wafv2_web_acl_association" "dr" {
  resource_arn = aws_lb.dr.arn
  web_acl_arn  = aws_wafv2_web_acl.dr.arn
}

data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }
}

resource "aws_launch_template" "app" {
  name_prefix            = "app-"
  image_id               = data.aws_ami.al2023.id
  instance_type          = "t3.small"
  vpc_security_group_ids = [aws_security_group.app.id]

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size = 20
      volume_type = "gp3"
      encrypted   = true
    }
  }

  user_data = base64encode(<<-EOT
    #!/bin/bash
    dnf install -y nginx openssl
    mkdir -p /etc/nginx/tls
    openssl req -x509 -nodes -newkey rsa:2048 -days 365 -subj "/CN=$(hostname)" -keyout /etc/nginx/tls/key.pem -out /etc/nginx/tls/cert.pem
    printf 'server {\n listen 443 ssl;\n ssl_certificate /etc/nginx/tls/cert.pem;\n ssl_certificate_key /etc/nginx/tls/key.pem;\n root /usr/share/nginx/html;\n}\n' > /etc/nginx/conf.d/tls.conf
    systemctl enable --now nginx
  EOT
  )
}

resource "aws_autoscaling_group" "app" {
  name                      = "app-asg"
  min_size                  = 1
  max_size                  = 4
  desired_capacity          = 1
  vpc_zone_identifier       = aws_subnet.dr_private[*].id
  target_group_arns         = [aws_lb_target_group.dr.arn]
  health_check_type         = "ELB"
  health_check_grace_period = 120

  launch_template {
    id      = aws_launch_template.app.id
    version = "$Latest"
  }

  tag {
    key                 = "Name"
    value               = "app"
    propagate_at_launch = true
  }
}

resource "aws_route53_health_check" "onprem" {
  ip_address        = "198.51.100.10"
  port              = 443
  type              = "HTTPS"
  resource_path     = "/health"
  failure_threshold = 3
  request_interval  = 30
  tags              = { Name = "onprem-primary" }
}

resource "aws_route53_record" "primary" {
  zone_id         = aws_route53_zone.svc.zone_id
  name            = "www.${var.zone_name}"
  type            = "A"
  ttl             = 60
  records         = ["198.51.100.10"]
  set_identifier  = "onprem-primary"
  health_check_id = aws_route53_health_check.onprem.id

  failover_routing_policy {
    type = "PRIMARY"
  }
}

resource "aws_route53_record" "secondary" {
  zone_id        = aws_route53_zone.svc.zone_id
  name           = "www.${var.zone_name}"
  type           = "A"
  set_identifier = "aws-dr"

  failover_routing_policy {
    type = "SECONDARY"
  }

  alias {
    name                   = aws_lb.dr.dns_name
    zone_id                = aws_lb.dr.zone_id
    evaluate_target_health = true
  }
}

resource "aws_vpn_gateway_route_propagation" "dr" {
  vpn_gateway_id = aws_vpn_gateway.onprem.id
  route_table_id = aws_route_table.dr_private.id
}

resource "aws_customer_gateway" "onprem" {
  bgp_asn    = 65000
  ip_address = "198.51.100.1"
  type       = "ipsec.1"
  tags       = { Name = "onprem-cgw" }
}

resource "aws_vpn_gateway" "onprem" {
  vpc_id = aws_vpc.dr.id
}

resource "aws_vpn_connection" "onprem" {
  customer_gateway_id = aws_customer_gateway.onprem.id
  vpn_gateway_id      = aws_vpn_gateway.onprem.id
  type                = "ipsec.1"
  static_routes_only  = true

  tunnel1_log_options {
    cloudwatch_log_options {
      log_enabled       = true
      log_group_arn     = aws_cloudwatch_log_group.onprem_vpn.arn
      log_output_format = "json"
    }
  }
  tunnel2_log_options {
    cloudwatch_log_options {
      log_enabled       = true
      log_group_arn     = aws_cloudwatch_log_group.onprem_vpn.arn
      log_output_format = "json"
    }
  }
}

resource "aws_cloudwatch_log_group" "onprem_vpn" {
  name              = "/vpn/onprem"
  retention_in_days = 365
}

resource "aws_vpn_connection_route" "onprem_0" {
  destination_cidr_block = "192.168.0.0/16"
  vpn_connection_id      = aws_vpn_connection.onprem.id
}
