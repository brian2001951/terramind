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
  name        = "https-inbound-only"
  description = "Allow inbound HTTPS (443) from anywhere; no other inbound traffic"
  vpc_id      = data.aws_vpc.default.id

  ingress {
    description      = "HTTPS from anywhere (IPv4)"
    from_port        = 443
    to_port          = 443
    protocol         = "tcp"
    cidr_blocks      = ["0.0.0.0/0"]
  }

  ingress {
    description      = "HTTPS from anywhere (IPv6)"
    from_port        = 443
    to_port          = 443
    protocol         = "tcp"
    ipv6_cidr_blocks = ["::/0"]
  }

  tags = {
    Name = "https-inbound-only"
  }
}

resource "aws_network_interface" "https_only" {
  description     = "ENI attaching https-inbound-only security group"
  subnet_id       = tolist(data.aws_subnets.default.ids)[0]
  security_groups = [aws_security_group.https_only.id]

  tags = {
    Name = "https-inbound-only-eni"
  }
}
