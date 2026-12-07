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

variable "acm_certificate_arn" {
  description = "ACM certificate ARN for HTTPS listeners"
  type        = string
}

data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }
}

resource "aws_kms_key" "data" {
  description             = "RDS encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_vpc" "sec" {
  cidr_block           = "10.160.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "sec-vpc" }
}

resource "aws_default_security_group" "sec" {
  vpc_id = aws_vpc.sec.id
}

resource "aws_subnet" "sec_private" {
  count             = 2
  vpc_id            = aws_vpc.sec.id
  cidr_block        = cidrsubnet(aws_vpc.sec.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "sec-private-${count.index}" }
}

resource "aws_route_table" "sec_private" {
  vpc_id = aws_vpc.sec.id
}

resource "aws_route_table_association" "sec_private" {
  count          = 2
  subnet_id      = aws_subnet.sec_private[count.index].id
  route_table_id = aws_route_table.sec_private.id
}

resource "aws_vpc" "svc" {
  cidr_block           = "10.161.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "svc-vpc" }
}

resource "aws_default_security_group" "svc" {
  vpc_id = aws_vpc.svc.id
}

resource "aws_internet_gateway" "svc" {
  vpc_id = aws_vpc.svc.id
}

resource "aws_subnet" "svc_public" {
  count             = 2
  vpc_id            = aws_vpc.svc.id
  cidr_block        = cidrsubnet(aws_vpc.svc.cidr_block, 8, count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "svc-public-${count.index}" }
}

resource "aws_route_table" "svc_public" {
  vpc_id = aws_vpc.svc.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.svc.id
  }
}

resource "aws_route_table_association" "svc_public" {
  count          = 2
  subnet_id      = aws_subnet.svc_public[count.index].id
  route_table_id = aws_route_table.svc_public.id
}

resource "aws_eip" "svc_nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "svc" {
  allocation_id = aws_eip.svc_nat.id
  subnet_id     = aws_subnet.svc_public[0].id
  depends_on    = [aws_internet_gateway.svc]
}

resource "aws_subnet" "svc_app" {
  count             = 2
  vpc_id            = aws_vpc.svc.id
  cidr_block        = cidrsubnet(aws_vpc.svc.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "svc-app-${count.index}" }
}

resource "aws_subnet" "svc_db" {
  count             = 2
  vpc_id            = aws_vpc.svc.id
  cidr_block        = cidrsubnet(aws_vpc.svc.cidr_block, 8, 20 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "svc-db-${count.index}" }
}

resource "aws_route_table" "svc_private" {
  vpc_id = aws_vpc.svc.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.svc.id
  }
}

resource "aws_route_table_association" "svc_app" {
  count          = 2
  subnet_id      = aws_subnet.svc_app[count.index].id
  route_table_id = aws_route_table.svc_private.id
}

resource "aws_route_table_association" "svc_db" {
  count          = 2
  subnet_id      = aws_subnet.svc_db[count.index].id
  route_table_id = aws_route_table.svc_private.id
}

resource "aws_vpc_peering_connection" "sec_svc" {
  vpc_id      = aws_vpc.sec.id
  peer_vpc_id = aws_vpc.svc.id
  auto_accept = true

  accepter {
    allow_remote_vpc_dns_resolution = true
  }
  requester {
    allow_remote_vpc_dns_resolution = true
  }
}

resource "aws_route" "sec_to_svc" {
  route_table_id            = aws_route_table.sec_private.id
  destination_cidr_block    = aws_vpc.svc.cidr_block
  vpc_peering_connection_id = aws_vpc_peering_connection.sec_svc.id
}

resource "aws_route" "svc_to_sec" {
  route_table_id            = aws_route_table.svc_private.id
  destination_cidr_block    = aws_vpc.sec.cidr_block
  vpc_peering_connection_id = aws_vpc_peering_connection.sec_svc.id
}

resource "aws_vpn_gateway_route_propagation" "sec" {
  vpn_gateway_id = aws_vpn_gateway.onprem.id
  route_table_id = aws_route_table.sec_private.id
}

resource "aws_customer_gateway" "onprem" {
  bgp_asn    = 65016
  ip_address = "198.51.100.16"
  type       = "ipsec.1"
  tags       = { Name = "onprem-cgw" }
}

resource "aws_vpn_gateway" "onprem" {
  vpc_id = aws_vpc.sec.id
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

resource "aws_security_group" "alb" {
  name        = "alb-sg"
  description = "Internet to ALB"
  vpc_id      = aws_vpc.svc.id
  ingress {
    description     = "HTTPS from internet"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = ["0.0.0.0/0"]
  }
  egress {
    description     = "HTTPS to app"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.svc.cidr_block]
  }
}

resource "aws_security_group" "app" {
  name        = "app-sg"
  description = "ALB and admin to app"
  vpc_id      = aws_vpc.svc.id
  ingress {
    description     = "HTTPS from ALB"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    security_groups = [aws_security_group.alb.id]
  }
  ingress {
    description     = "SSH from security VPC"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.sec.cidr_block]
  }
  egress {
    description     = "MySQL to db"
    from_port       = 3306
    to_port         = 3306
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.svc.cidr_block]
  }
  egress {
    description     = "HTTPS updates"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "db" {
  name        = "db-sg"
  description = "App to MySQL"
  vpc_id      = aws_vpc.svc.id
  ingress {
    description     = "MySQL from app"
    from_port       = 3306
    to_port         = 3306
    protocol        = "tcp"
    security_groups = [aws_security_group.app.id]
  }
}

data "aws_elb_service_account" "main" {}

resource "aws_s3_bucket" "svc_logs" {
  bucket = "svc-alb-logs-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "svc_logs" {
  bucket = aws_s3_bucket.svc_logs.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "svc_logs" {
  bucket                  = aws_s3_bucket.svc_logs.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "svc_logs" {
  bucket = aws_s3_bucket.svc_logs.id
  versioning_configuration {
    status = "Enabled"
  }
}

data "aws_iam_policy_document" "svc_logs" {
  statement {
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.svc_logs.arn}/*"]
    principals {
      type        = "AWS"
      identifiers = [data.aws_elb_service_account.main.arn]
    }
  }
}

resource "aws_s3_bucket_policy" "svc_logs" {
  bucket = aws_s3_bucket.svc_logs.id
  policy = data.aws_iam_policy_document.svc_logs.json
}

resource "aws_lb" "svc" {
  name                       = "svc-alb"
  load_balancer_type         = "application"
  internal                   = false
  security_groups            = [aws_security_group.alb.id]
  subnets                    = aws_subnet.svc_public[*].id
  drop_invalid_header_fields = true
  enable_deletion_protection = true

  access_logs {
    bucket  = aws_s3_bucket.svc_logs.id
    enabled = true
  }
}

resource "aws_lb_target_group" "svc" {
  name     = "svc-tg"
  port     = 443
  protocol = "HTTPS"
  vpc_id   = aws_vpc.svc.id

  health_check {
    path     = "/"
    protocol = "HTTPS"
    matcher  = "200"
  }
}

resource "aws_lb_listener" "svc" {
  load_balancer_arn = aws_lb.svc.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.acm_certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.svc.arn
  }
}

resource "aws_wafv2_web_acl" "svc" {
  name  = "svc-waf"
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
    metric_name                = "svc-waf"
    sampled_requests_enabled   = true
  }
}

resource "aws_cloudwatch_log_group" "svc_waf" {
  name              = "aws-waf-logs-svc"
  retention_in_days = 365
}

resource "aws_wafv2_web_acl_logging_configuration" "svc" {
  resource_arn            = aws_wafv2_web_acl.svc.arn
  log_destination_configs = [aws_cloudwatch_log_group.svc_waf.arn]
}

resource "aws_wafv2_web_acl_association" "svc" {
  resource_arn = aws_lb.svc.arn
  web_acl_arn  = aws_wafv2_web_acl.svc.arn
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
  min_size                  = 2
  max_size                  = 6
  desired_capacity          = 2
  vpc_zone_identifier       = aws_subnet.svc_app[*].id
  target_group_arns         = [aws_lb_target_group.svc.arn]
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

resource "aws_db_subnet_group" "db" {
  name       = "db-subnets"
  subnet_ids = aws_subnet.svc_db[*].id
}

resource "aws_db_parameter_group" "db" {
  name   = "db-mysql80"
  family = "mysql8.0"

  parameter {
    name  = "require_secure_transport"
    value = "1"
  }
  parameter {
    name  = "general_log"
    value = "1"
  }
  parameter {
    name  = "slow_query_log"
    value = "1"
  }
}

resource "aws_db_instance" "db" {
  identifier                          = "db-mysql"
  engine                              = "mysql"
  engine_version                      = "8.0"
  instance_class                      = "db.t3.medium"
  allocated_storage                   = 50
  storage_type                        = "gp3"
  storage_encrypted                   = true
  kms_key_id                          = aws_kms_key.data.arn
  username                            = "admin"
  manage_master_user_password         = true
  db_subnet_group_name                = aws_db_subnet_group.db.name
  vpc_security_group_ids              = [aws_security_group.db.id]
  parameter_group_name                = aws_db_parameter_group.db.name
  multi_az                            = true
  publicly_accessible                 = false
  backup_retention_period             = 7
  deletion_protection                 = true
  copy_tags_to_snapshot               = true
  auto_minor_version_upgrade          = true
  iam_database_authentication_enabled = true
  performance_insights_enabled        = true
  performance_insights_kms_key_id     = aws_kms_key.data.arn
  enabled_cloudwatch_logs_exports     = ["error", "general", "slowquery"]
  skip_final_snapshot                 = false
  final_snapshot_identifier           = "db-final"
}
