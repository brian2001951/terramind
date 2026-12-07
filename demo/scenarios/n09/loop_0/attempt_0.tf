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

resource "aws_kms_key" "ops" {
  description             = "Session logs encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_kms_key_policy" "ops" {
  key_id = aws_kms_key.ops.id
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
        Principal = { Service = ["logs.ap-northeast-2.amazonaws.com"] }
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

resource "aws_vpc" "ops" {
  cidr_block           = "10.90.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "ops-vpc" }
}

resource "aws_default_security_group" "ops" {
  vpc_id = aws_vpc.ops.id
}

resource "aws_subnet" "ops_private" {
  count             = 2
  vpc_id            = aws_vpc.ops.id
  cidr_block        = cidrsubnet(aws_vpc.ops.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "ops-private-${count.index}" }
}

resource "aws_route_table" "ops_private" {
  vpc_id = aws_vpc.ops.id
}

resource "aws_route_table_association" "ops_private" {
  count          = 2
  subnet_id      = aws_subnet.ops_private[count.index].id
  route_table_id = aws_route_table.ops_private.id
}

resource "aws_security_group" "app" {
  name        = "app-sg"
  description = "App instances - no inbound, SSM via endpoints"
  vpc_id      = aws_vpc.ops.id
  egress {
    description     = "HTTPS to VPC endpoints"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.ops.cidr_block]
  }
}

resource "aws_security_group" "vpce" {
  name        = "vpce-sg"
  description = "SSM interface endpoints"
  vpc_id      = aws_vpc.ops.id
  ingress {
    description     = "HTTPS from VPC"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.ops.cidr_block]
  }
}

resource "aws_security_group" "vpn" {
  name        = "vpn-sg"
  description = "Client VPN ENIs"
  vpc_id      = aws_vpc.ops.id
  egress {
    description     = "HTTPS to apps in VPC"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.ops.cidr_block]
  }
}

resource "aws_vpc_endpoint" "ssm" {
  for_each            = toset(["ssm", "ssmmessages", "ec2messages", "logs", "kms"])
  vpc_id              = aws_vpc.ops.id
  service_name        = "com.amazonaws.ap-northeast-2.${each.value}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = aws_subnet.ops_private[*].id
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
  name               = "ops-ssm-managed"
  assume_role_policy = data.aws_iam_policy_document.app_assume.json
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.app.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "session_logs" {
  name = "session-logs"
  role = aws_iam_role.app.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
        Resource = "${aws_cloudwatch_log_group.sessions.arn}:*"
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = aws_kms_key.ops.arn
      }
    ]
  })
}

resource "aws_iam_instance_profile" "app" {
  name = "ops-ssm-managed"
  role = aws_iam_role.app.name
}

resource "aws_instance" "app" {
  count                  = 2
  ami                    = data.aws_ami.al2023.id
  instance_type          = "t3.small"
  subnet_id              = aws_subnet.ops_private[count.index].id
  vpc_security_group_ids = [aws_security_group.app.id]
  iam_instance_profile   = aws_iam_instance_profile.app.name
  ebs_optimized          = true

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    encrypted   = true
    volume_type = "gp3"
  }

  tags = { Name = "ops-app-${count.index}" }
}

resource "aws_cloudwatch_log_group" "sessions" {
  name              = "/ssm/session-manager"
  retention_in_days = 365
  kms_key_id        = aws_kms_key.ops.arn
}

resource "aws_ssm_document" "session_prefs" {
  name            = "SSM-SessionManagerRunShell"
  document_type   = "Session"
  document_format = "JSON"
  content = jsonencode({
    schemaVersion = "1.0"
    description   = "Session Manager preferences"
    sessionType   = "Standard_Stream"
    inputs = {
      cloudWatchLogGroupName      = aws_cloudwatch_log_group.sessions.name
      cloudWatchEncryptionEnabled = true
      cloudWatchStreamingEnabled  = true
      kmsKeyId                    = aws_kms_key.ops.key_id
      runAsEnabled                = false
      idleSessionTimeout          = "20"
    }
  })
}

variable "vpn_server_certificate_arn" {
  description = "ACM certificate ARN for the Client VPN server"
  type        = string
}

variable "vpn_client_root_certificate_arn" {
  description = "ACM certificate ARN of the client root CA"
  type        = string
}

resource "aws_cloudwatch_log_group" "ops_vpn" {
  name              = "/client-vpn/ops"
  retention_in_days = 365
}

resource "aws_cloudwatch_log_stream" "ops_vpn" {
  name           = "connections"
  log_group_name = aws_cloudwatch_log_group.ops_vpn.name
}

resource "aws_ec2_client_vpn_endpoint" "ops" {
  description            = "ops client vpn"
  server_certificate_arn = var.vpn_server_certificate_arn
  client_cidr_block      = "172.20.0.0/22"
  vpc_id                 = aws_vpc.ops.id
  security_group_ids     = [aws_security_group.vpn.id]
  split_tunnel           = true
  session_timeout_hours  = 8

  authentication_options {
    type                       = "certificate-authentication"
    root_certificate_chain_arn = var.vpn_client_root_certificate_arn
  }

  connection_log_options {
    enabled               = true
    cloudwatch_log_group  = aws_cloudwatch_log_group.ops_vpn.name
    cloudwatch_log_stream = aws_cloudwatch_log_stream.ops_vpn.name
  }
}

resource "aws_ec2_client_vpn_network_association" "ops" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.ops.id
  subnet_id              = aws_subnet.ops_private[0].id
}

resource "aws_ec2_client_vpn_authorization_rule" "ops" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.ops.id
  target_network_cidr    = aws_vpc.ops.cidr_block
  authorize_all_groups   = true
}
