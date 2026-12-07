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

provider "aws" {
  alias  = "use1"
  region = "us-east-1"
}

data "aws_caller_identity" "current" {}

data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }
}

resource "aws_kms_key" "data" {
  description             = "game data encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

variable "zone_name" {
  description = "Public hosted zone for the game"
  type        = string
  default     = "game.example.com"
}

resource "aws_vpc" "game" {
  cidr_block           = "10.35.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "game-vpc" }
}

resource "aws_default_security_group" "game" {
  vpc_id = aws_vpc.game.id
}

resource "aws_internet_gateway" "game" {
  vpc_id = aws_vpc.game.id
}

resource "aws_subnet" "game_public" {
  count             = 2
  vpc_id            = aws_vpc.game.id
  cidr_block        = cidrsubnet(aws_vpc.game.cidr_block, 8, count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "game-public-${count.index}" }
}

resource "aws_route_table" "game_public" {
  vpc_id = aws_vpc.game.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.game.id
  }
}

resource "aws_route_table_association" "game_public" {
  count          = 2
  subnet_id      = aws_subnet.game_public[count.index].id
  route_table_id = aws_route_table.game_public.id
}

resource "aws_eip" "game_nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "game" {
  allocation_id = aws_eip.game_nat.id
  subnet_id     = aws_subnet.game_public[0].id
  depends_on    = [aws_internet_gateway.game]
}

resource "aws_subnet" "game_srv" {
  count             = 2
  vpc_id            = aws_vpc.game.id
  cidr_block        = cidrsubnet(aws_vpc.game.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "game-srv-${count.index}" }
}

resource "aws_subnet" "game_data" {
  count             = 2
  vpc_id            = aws_vpc.game.id
  cidr_block        = cidrsubnet(aws_vpc.game.cidr_block, 8, 20 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "game-data-${count.index}" }
}

resource "aws_route_table" "game_private" {
  vpc_id = aws_vpc.game.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.game.id
  }
}

resource "aws_route_table_association" "game_srv" {
  count          = 2
  subnet_id      = aws_subnet.game_srv[count.index].id
  route_table_id = aws_route_table.game_private.id
}

resource "aws_route_table_association" "game_data" {
  count          = 2
  subnet_id      = aws_subnet.game_data[count.index].id
  route_table_id = aws_route_table.game_private.id
}

resource "aws_security_group" "srv" {
  name        = "srv-sg"
  description = "Game clients to game servers"
  vpc_id      = aws_vpc.game.id
  ingress {
    description     = "Game TCP from players"
    from_port       = 7777
    to_port         = 7777
    protocol        = "tcp"
    cidr_blocks     = ["0.0.0.0/0"]
  }
  egress {
    description     = "MySQL"
    from_port       = 3306
    to_port         = 3306
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.game.cidr_block]
  }
  egress {
    description     = "Redis"
    from_port       = 6379
    to_port         = 6379
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.game.cidr_block]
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
  description = "Game servers to MySQL"
  vpc_id      = aws_vpc.game.id
  ingress {
    description     = "MySQL from game servers"
    from_port       = 3306
    to_port         = 3306
    protocol        = "tcp"
    security_groups = [aws_security_group.srv.id]
  }
}

resource "aws_security_group" "cache" {
  name        = "cache-sg"
  description = "Game servers to Redis"
  vpc_id      = aws_vpc.game.id
  ingress {
    description     = "Redis from game servers"
    from_port       = 6379
    to_port         = 6379
    protocol        = "tcp"
    security_groups = [aws_security_group.srv.id]
  }
}

data "aws_elb_service_account" "main" {}

resource "aws_s3_bucket" "nlb_logs" {
  bucket = "nlb-alb-logs-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "nlb_logs" {
  bucket = aws_s3_bucket.nlb_logs.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "nlb_logs" {
  bucket                  = aws_s3_bucket.nlb_logs.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "nlb_logs" {
  bucket = aws_s3_bucket.nlb_logs.id
  versioning_configuration {
    status = "Enabled"
  }
}

data "aws_iam_policy_document" "nlb_logs" {
  statement {
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.nlb_logs.arn}/*"]
    principals {
      type        = "AWS"
      identifiers = [data.aws_elb_service_account.main.arn]
    }
  }
}

resource "aws_s3_bucket_policy" "nlb_logs" {
  bucket = aws_s3_bucket.nlb_logs.id
  policy = data.aws_iam_policy_document.nlb_logs.json
}

resource "aws_lb" "game" {
  name                             = "game-nlb"
  load_balancer_type               = "network"
  subnets                          = aws_subnet.game_public[*].id
  enable_cross_zone_load_balancing = true
  enable_deletion_protection       = true

  access_logs {
    bucket  = aws_s3_bucket.nlb_logs.id
    enabled = true
  }
}

resource "aws_lb_target_group" "game" {
  name     = "game-tcp-7777"
  port     = 7777
  protocol = "TCP"
  vpc_id   = aws_vpc.game.id

  health_check {
    protocol = "TCP"
  }
}

resource "aws_lb_listener" "game" {
  load_balancer_arn = aws_lb.game.arn
  port              = 7777
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.game.arn
  }
}

resource "aws_launch_template" "srv" {
  name_prefix            = "srv-"
  image_id               = data.aws_ami.al2023.id
  instance_type          = "c6i.large"
  vpc_security_group_ids = [aws_security_group.srv.id]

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
    echo start-game-server
  EOT
  )
}

resource "aws_autoscaling_group" "srv" {
  name                      = "srv-asg"
  min_size                  = 2
  max_size                  = 20
  desired_capacity          = 2
  vpc_zone_identifier       = aws_subnet.game_srv[*].id
  target_group_arns         = [aws_lb_target_group.game.arn]
  health_check_type         = "ELB"
  health_check_grace_period = 120

  launch_template {
    id      = aws_launch_template.srv.id
    version = "$Latest"
  }

  tag {
    key                 = "Name"
    value               = "srv"
    propagate_at_launch = true
  }
}

resource "aws_db_subnet_group" "db" {
  name       = "db-subnets"
  subnet_ids = aws_subnet.game_data[*].id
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

resource "aws_elasticache_subnet_group" "sessions" {
  name       = "game-sessions"
  subnet_ids = aws_subnet.game_data[*].id
}

resource "random_password" "redis" {
  length  = 32
  special = false
}

resource "aws_elasticache_replication_group" "sessions" {
  replication_group_id       = "game-sessions"
  description                = "Player session cache"
  engine                     = "redis"
  node_type                  = "cache.t3.medium"
  num_cache_clusters         = 2
  automatic_failover_enabled = true
  multi_az_enabled           = true
  subnet_group_name          = aws_elasticache_subnet_group.sessions.name
  security_group_ids         = [aws_security_group.cache.id]
  at_rest_encryption_enabled = true
  kms_key_id                 = aws_kms_key.data.arn
  transit_encryption_enabled = true
  auth_token                 = random_password.redis.result
  snapshot_retention_limit   = 7
}


resource "aws_route53_zone" "game" {
  name = var.zone_name
}

data "aws_iam_policy_document" "game_dnssec" {
  statement {
    sid       = "EnableRoot"
    actions   = ["kms:*"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }
  statement {
    sid       = "Route53DNSSEC"
    actions   = ["kms:DescribeKey", "kms:GetPublicKey", "kms:Sign"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["dnssec-route53.amazonaws.com"]
    }
  }
  statement {
    sid       = "Route53Grant"
    actions   = ["kms:CreateGrant"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["dnssec-route53.amazonaws.com"]
    }
    condition {
      test     = "Bool"
      variable = "kms:GrantIsForAWSResource"
      values   = ["true"]
    }
  }
}

resource "aws_kms_key" "game_dnssec" {
  provider                 = aws.use1
  description              = "DNSSEC KSK for game"
  customer_master_key_spec = "ECC_NIST_P256"
  key_usage                = "SIGN_VERIFY"
  deletion_window_in_days  = 7
  policy                   = data.aws_iam_policy_document.game_dnssec.json
}

resource "aws_route53_key_signing_key" "game" {
  hosted_zone_id             = aws_route53_zone.game.id
  key_management_service_arn = aws_kms_key.game_dnssec.arn
  name                       = "game-ksk"
}

resource "aws_route53_hosted_zone_dnssec" "game" {
  hosted_zone_id = aws_route53_key_signing_key.game.hosted_zone_id
}

resource "aws_cloudwatch_log_group" "game_dns" {
  provider          = aws.use1
  name              = "/aws/route53/game"
  retention_in_days = 365
}

data "aws_iam_policy_document" "game_dns_logs" {
  statement {
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["arn:aws:logs:*:*:log-group:/aws/route53/*"]
    principals {
      type        = "Service"
      identifiers = ["route53.amazonaws.com"]
    }
  }
}

resource "aws_cloudwatch_log_resource_policy" "game_dns" {
  provider        = aws.use1
  policy_name     = "game-route53-query-logging"
  policy_document = data.aws_iam_policy_document.game_dns_logs.json
}

resource "aws_route53_query_log" "game" {
  cloudwatch_log_group_arn = aws_cloudwatch_log_group.game_dns.arn
  zone_id                  = aws_route53_zone.game.zone_id
  depends_on               = [aws_cloudwatch_log_resource_policy.game_dns]
}

resource "aws_route53_record" "play" {
  zone_id        = aws_route53_zone.game.zone_id
  name           = "play.${var.zone_name}"
  type           = "A"
  set_identifier = "seoul"

  latency_routing_policy {
    region = "ap-northeast-2"
  }

  alias {
    name                   = aws_lb.game.dns_name
    zone_id                = aws_lb.game.zone_id
    evaluate_target_health = true
  }
}

resource "aws_s3_bucket" "patch" {
  bucket = "game-patch-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "patch" {
  bucket = aws_s3_bucket.patch.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "patch" {
  bucket                  = aws_s3_bucket.patch.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "patch" {
  bucket = aws_s3_bucket.patch.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_cloudfront_origin_access_control" "patch" {
  name                              = "game-patch-oac"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

resource "aws_cloudfront_response_headers_policy" "patch" {
  name = "game-patch-headers"
  security_headers_config {
    strict_transport_security {
      access_control_max_age_sec = 31536000
      include_subdomains         = true
      preload                    = true
      override                   = true
    }
    content_type_options {
      override = true
    }
  }
}

variable "patch_certificate_arn" {
  description = "ACM certificate (us-east-1) for the patch CDN domain"
  type        = string
}

resource "aws_cloudfront_distribution" "patch" {
  enabled             = true
  default_root_object = "index.html"
  aliases = ["patch.${var.zone_name}"]

  origin {
    domain_name              = aws_s3_bucket.patch.bucket_regional_domain_name
    origin_id                = "patch"
    origin_access_control_id = aws_cloudfront_origin_access_control.patch.id
  }

  default_cache_behavior {
    target_origin_id           = "patch"
    viewer_protocol_policy     = "redirect-to-https"
    allowed_methods            = ["GET", "HEAD"]
    cached_methods             = ["GET", "HEAD"]
    cache_policy_id            = "658327ea-f89d-4fab-a63d-7e88639e58f6"
    response_headers_policy_id = aws_cloudfront_response_headers_policy.patch.id
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    acm_certificate_arn      = var.patch_certificate_arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2021"
  }
}

resource "aws_s3_bucket_policy" "patch" {
  bucket = aws_s3_bucket.patch.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "cloudfront.amazonaws.com" }
      Action    = "s3:GetObject"
      Resource  = "${aws_s3_bucket.patch.arn}/*"
      Condition = { StringEquals = { "AWS:SourceArn" = aws_cloudfront_distribution.patch.arn } }
    }]
  })
}

resource "aws_customer_gateway" "office" {
  bgp_asn    = 65040
  ip_address = "198.51.100.40"
  type       = "ipsec.1"
  tags       = { Name = "office-cgw" }
}

resource "aws_vpn_gateway" "office" {
  vpc_id = aws_vpc.game.id
}

resource "aws_vpn_connection" "office" {
  customer_gateway_id = aws_customer_gateway.office.id
  vpn_gateway_id      = aws_vpn_gateway.office.id
  type                = "ipsec.1"
  static_routes_only  = true

  tunnel1_log_options {
    cloudwatch_log_options {
      log_enabled       = true
      log_group_arn     = aws_cloudwatch_log_group.office_vpn.arn
      log_output_format = "json"
    }
  }
  tunnel2_log_options {
    cloudwatch_log_options {
      log_enabled       = true
      log_group_arn     = aws_cloudwatch_log_group.office_vpn.arn
      log_output_format = "json"
    }
  }
}

resource "aws_cloudwatch_log_group" "office_vpn" {
  name              = "/vpn/office"
  retention_in_days = 365
}

resource "aws_vpn_connection_route" "office_0" {
  destination_cidr_block = "172.16.0.0/16"
  vpn_connection_id      = aws_vpn_connection.office.id
}
