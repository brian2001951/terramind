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

variable "auth_token" {
  description = "Redis AUTH token (16-128 printable characters, no spaces, '@', '\"', or '/'). Required when transit encryption is enabled."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.auth_token) >= 16 && length(var.auth_token) <= 128
    error_message = "auth_token must be between 16 and 128 characters."
  }
}

data "aws_availability_zones" "available" {
  state = "available"
}

resource "aws_kms_key" "redis" {
  description             = "CMK for ElastiCache Redis replication group encryption at rest"
  enable_key_rotation     = true
  deletion_window_in_days = 30

  tags = {
    Name = "redis-rg-cmk"
  }
}

resource "aws_kms_alias" "redis" {
  name          = "alias/redis-rg"
  target_key_id = aws_kms_key.redis.key_id
}

resource "aws_vpc" "redis" {
  cidr_block           = "10.42.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "redis-vpc"
  }
}

resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.redis.id

  # No ingress or egress rules: all traffic on the default security group is denied.

  tags = {
    Name = "redis-vpc-default-sg-restricted"
  }
}

resource "aws_subnet" "private_a" {
  vpc_id                  = aws_vpc.redis.id
  cidr_block              = "10.42.1.0/24"
  availability_zone       = data.aws_availability_zones.available.names[0]
  map_public_ip_on_launch = false

  tags = {
    Name = "redis-private-a"
  }
}

resource "aws_subnet" "private_b" {
  vpc_id                  = aws_vpc.redis.id
  cidr_block              = "10.42.2.0/24"
  availability_zone       = data.aws_availability_zones.available.names[1]
  map_public_ip_on_launch = false

  tags = {
    Name = "redis-private-b"
  }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.redis.id

  tags = {
    Name = "redis-private-rt"
  }
}

resource "aws_route_table_association" "private_a" {
  subnet_id      = aws_subnet.private_a.id
  route_table_id = aws_route_table.private.id
}

resource "aws_route_table_association" "private_b" {
  subnet_id      = aws_subnet.private_b.id
  route_table_id = aws_route_table.private.id
}

resource "aws_elasticache_subnet_group" "redis" {
  name        = "redis-private-subnet-group"
  description = "Private subnets for Redis replication group"
  subnet_ids  = [aws_subnet.private_a.id, aws_subnet.private_b.id]
}

resource "aws_elasticache_parameter_group" "redis" {
  name        = "redis-rg-params"
  family      = "redis7"
  description = "Custom parameter group for Redis replication group"

  tags = {
    Name = "redis-rg-params"
  }
}

resource "aws_security_group" "redis" {
  name        = "redis-sg"
  description = "Allow Redis access from within the VPC private subnets only"
  vpc_id      = aws_vpc.redis.id

  ingress {
    description = "Redis TLS from private subnets"
    from_port   = 6379
    to_port     = 6379
    protocol    = "tcp"
    cidr_blocks = [aws_subnet.private_a.cidr_block, aws_subnet.private_b.cidr_block]
  }

  tags = {
    Name = "redis-sg"
  }
}

resource "aws_elasticache_replication_group" "redis" {
  replication_group_id       = "redis-rg"
  description                = "Redis replication group with one replica across two AZs"
  engine                     = "redis"
  engine_version             = "7.1"
  node_type                  = "cache.t4g.micro"
  port                       = 6379
  parameter_group_name       = aws_elasticache_parameter_group.redis.name
  num_cache_clusters         = 2
  automatic_failover_enabled = true
  multi_az_enabled           = true

  subnet_group_name  = aws_elasticache_subnet_group.redis.name
  security_group_ids = [aws_security_group.redis.id]

  at_rest_encryption_enabled = true
  kms_key_id                 = aws_kms_key.redis.arn
  transit_encryption_enabled = true
  auth_token                 = var.auth_token

  snapshot_retention_limit   = 7
  auto_minor_version_upgrade = true
  apply_immediately          = false

  tags = {
    Name = "redis-rg"
  }
}

output "redis_primary_endpoint_address" {
  description = "Primary endpoint address for the Redis replication group"
  value       = aws_elasticache_replication_group.redis.primary_endpoint_address
}

output "redis_reader_endpoint_address" {
  description = "Reader endpoint address for the Redis replication group"
  value       = aws_elasticache_replication_group.redis.reader_endpoint_address
}
