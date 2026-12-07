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

resource "aws_vpc" "biz" {
  cidr_block           = "10.220.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "biz-vpc" }
}

resource "aws_default_security_group" "biz" {
  vpc_id = aws_vpc.biz.id
}

resource "aws_subnet" "biz_private" {
  count             = 2
  vpc_id            = aws_vpc.biz.id
  cidr_block        = cidrsubnet(aws_vpc.biz.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "biz-private-${count.index}" }
}

resource "aws_route_table" "biz_private" {
  vpc_id = aws_vpc.biz.id
}

resource "aws_route_table_association" "biz_private" {
  count          = 2
  subnet_id      = aws_subnet.biz_private[count.index].id
  route_table_id = aws_route_table.biz_private.id
}

resource "aws_vpc" "inet" {
  cidr_block           = "10.221.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "inet-vpc" }
}

resource "aws_default_security_group" "inet" {
  vpc_id = aws_vpc.inet.id
}

resource "aws_internet_gateway" "inet" {
  vpc_id = aws_vpc.inet.id
}

resource "aws_subnet" "inet_public" {
  count             = 2
  vpc_id            = aws_vpc.inet.id
  cidr_block        = cidrsubnet(aws_vpc.inet.cidr_block, 8, count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "inet-public-${count.index}" }
}

resource "aws_route_table" "inet_public" {
  vpc_id = aws_vpc.inet.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.inet.id
  }
}

resource "aws_route_table_association" "inet_public" {
  count          = 2
  subnet_id      = aws_subnet.inet_public[count.index].id
  route_table_id = aws_route_table.inet_public.id
}

resource "aws_eip" "inet_nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "inet" {
  allocation_id = aws_eip.inet_nat.id
  subnet_id     = aws_subnet.inet_public[0].id
  depends_on    = [aws_internet_gateway.inet]
}

resource "aws_subnet" "inet_private" {
  count             = 2
  vpc_id            = aws_vpc.inet.id
  cidr_block        = cidrsubnet(aws_vpc.inet.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "inet-private-${count.index}" }
}

resource "aws_route_table" "inet_private" {
  vpc_id = aws_vpc.inet.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.inet.id
  }
}

resource "aws_route_table_association" "inet_private" {
  count          = 2
  subnet_id      = aws_subnet.inet_private[count.index].id
  route_table_id = aws_route_table.inet_private.id
}

resource "aws_s3_bucket" "biz" {
  bucket = "biz-docs-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_server_side_encryption_configuration" "biz" {
  bucket = aws_s3_bucket.biz.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "biz" {
  bucket                  = aws_s3_bucket.biz.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "biz" {
  bucket = aws_s3_bucket.biz.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_vpc_endpoint" "biz_s3" {
  vpc_id            = aws_vpc.biz.id
  service_name      = "com.amazonaws.ap-northeast-2.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.biz_private.id]

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = "*"
      Action    = ["s3:GetObject", "s3:PutObject", "s3:ListBucket"]
      Resource  = [aws_s3_bucket.biz.arn, "${aws_s3_bucket.biz.arn}/*"]
    }]
  })
}

resource "aws_s3_bucket_policy" "biz" {
  bucket = aws_s3_bucket.biz.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "OnlyFromBusinessVpcEndpoint"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.biz.arn, "${aws_s3_bucket.biz.arn}/*"]
      Condition = { StringNotEquals = { "aws:sourceVpce" = aws_vpc_endpoint.biz_s3.id } }
    }]
  })
}
