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

data "aws_vpc" "default" {
  default = true
}

data "aws_subnets" "default" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default.id]
  }
}

resource "aws_security_group" "https_only" {
  name        = "allow-https-inbound"
  description = "Allow inbound HTTPS (443) from anywhere; no other inbound traffic"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description = "HTTPS from IPv4 anywhere"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description      = "HTTPS from IPv6 anywhere"
    from_port        = 443
    to_port          = 443
    protocol         = "tcp"
    ipv6_cidr_blocks = ["::/0"]
  }

  tags = {
    Name = "allow-https-inbound"
  }
}

resource "aws_network_interface" "https_only" {
  subnet_id       = sort(data.aws_subnets.default.ids)[0]
  security_groups = [aws_security_group.https_only.id]
  description     = "ENI attached to allow-https-inbound security group"

  tags = {
    Name = "allow-https-inbound-eni"
  }
}

output "security_group_id" {
  description = "ID of the HTTPS-only security group"
  value       = aws_security_group.https_only.id
}
