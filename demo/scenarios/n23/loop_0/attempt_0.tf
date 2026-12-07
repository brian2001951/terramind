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


resource "aws_kms_key" "outpost" {
  description             = "Outpost EBS encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }
}

variable "outpost_arn" {
  description = "ARN of the existing AWS Outpost in the on-premises data center"
  type        = string
}

variable "outpost_az" {
  description = "Availability Zone the Outpost is anchored to"
  type        = string
  default     = "ap-northeast-2a"
}

resource "aws_vpc" "hybrid" {
  cidr_block           = "10.230.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "hybrid-vpc" }
}

resource "aws_default_security_group" "hybrid" {
  vpc_id = aws_vpc.hybrid.id
}

resource "aws_subnet" "hybrid_private" {
  count             = 1
  vpc_id            = aws_vpc.hybrid.id
  cidr_block        = cidrsubnet(aws_vpc.hybrid.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "hybrid-private-${count.index}" }
}

resource "aws_route_table" "hybrid_private" {
  vpc_id = aws_vpc.hybrid.id
}

resource "aws_route_table_association" "hybrid_private" {
  count          = 1
  subnet_id      = aws_subnet.hybrid_private[count.index].id
  route_table_id = aws_route_table.hybrid_private.id
}

resource "aws_subnet" "outpost" {
  vpc_id            = aws_vpc.hybrid.id
  cidr_block        = "10.230.100.0/24"
  availability_zone = var.outpost_az
  outpost_arn       = var.outpost_arn
  tags              = { Name = "hybrid-outpost" }
}

resource "aws_route_table_association" "outpost" {
  subnet_id      = aws_subnet.outpost.id
  route_table_id = aws_route_table.hybrid_private.id
}

resource "aws_vpn_gateway_route_propagation" "hybrid" {
  vpn_gateway_id = aws_vpn_gateway.dc.id
  route_table_id = aws_route_table.hybrid_private.id
}

resource "aws_security_group" "app" {
  name        = "app-sg"
  description = "Outpost application"
  vpc_id      = aws_vpc.hybrid.id
  ingress {
    description     = "HTTPS from data center"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = ["192.168.0.0/16"]
  }
  egress {
    description     = "HTTPS to data center and region"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = ["192.168.0.0/16", "10.230.0.0/16"]
  }
}

resource "aws_instance" "app" {
  ami                    = data.aws_ami.al2023.id
  instance_type          = "m5.large"
  subnet_id              = aws_subnet.outpost.id
  vpc_security_group_ids = [aws_security_group.app.id]
  ebs_optimized          = true

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    encrypted  = true
    kms_key_id = aws_kms_key.outpost.arn
  }

  tags = { Name = "outpost-app" }
}

resource "aws_ebs_volume" "data" {
  availability_zone = var.outpost_az
  outpost_arn       = var.outpost_arn
  size              = 200
  type              = "gp2"
  encrypted         = true
  kms_key_id        = aws_kms_key.outpost.arn
  tags              = { Name = "outpost-app-data" }
}

resource "aws_volume_attachment" "data" {
  device_name = "/dev/sdf"
  volume_id   = aws_ebs_volume.data.id
  instance_id = aws_instance.app.id
}

resource "aws_customer_gateway" "dc" {
  bgp_asn    = 65030
  ip_address = "198.51.100.30"
  type       = "ipsec.1"
  tags       = { Name = "dc-cgw" }
}

resource "aws_vpn_gateway" "dc" {
  vpc_id = aws_vpc.hybrid.id
}

resource "aws_vpn_connection" "dc" {
  customer_gateway_id = aws_customer_gateway.dc.id
  vpn_gateway_id      = aws_vpn_gateway.dc.id
  type                = "ipsec.1"
  static_routes_only  = true

  tunnel1_log_options {
    cloudwatch_log_options {
      log_enabled       = true
      log_group_arn     = aws_cloudwatch_log_group.dc_vpn.arn
      log_output_format = "json"
    }
  }
  tunnel2_log_options {
    cloudwatch_log_options {
      log_enabled       = true
      log_group_arn     = aws_cloudwatch_log_group.dc_vpn.arn
      log_output_format = "json"
    }
  }
}

resource "aws_cloudwatch_log_group" "dc_vpn" {
  name              = "/vpn/dc"
  retention_in_days = 365
}

resource "aws_vpn_connection_route" "dc_0" {
  destination_cidr_block = "192.168.0.0/16"
  vpn_connection_id      = aws_vpn_connection.dc.id
}
