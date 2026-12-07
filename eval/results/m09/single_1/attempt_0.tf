terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
  }
}

provider "aws" {
  region = "ap-northeast-2"
}

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  name_prefix = "redis-demo"
}

# ------------------------------------------------------------------
# Networking: new VPC with two private subnets (no internet route)
# ------------------------------------------------------------------
resource "aws_vpc" "this" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${local.name_prefix}-vpc"
  }
}

resource "aws_subnet" "private" {
  count = 2

  vpc_id            = aws_vpc.this.id
  cidr_block        = cidrsubnet(aws_vpc.this.cidr_block, 8, count.index + 1)
  availability_zone = data.aws_availability_zones.available.names[count.index]

  map_public_ip_on_launch = false

  tags = {
    Name = "${local.name_prefix}-private-${count.index + 1}"
  }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.this.id

  tags = {
    Name = "${local.name_prefix}-private-rt"
  }
}

resource "aws_route_table_association" "private" {
  count = 2

  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

resource "aws_elasticache_subnet_group" "this" {
  name        = "${local.name_prefix}-subnet-group"
  description = "Private subnets for Redis replication group"
  subnet_ids  = aws_subnet.private[*].id
}

# ------------------------------------------------------------------
# Security group: only allow Redis port from inside the VPC
# ------------------------------------------------------------------
resource "aws_security_group" "redis" {
  name        = "${local.name_prefix}-sg"
  description = "Allow Redis TLS traffic from within the VPC only"
  vpc_id      = aws_vpc.this.id

  tags = {
    Name = "${local.name_prefix}-sg"
  }
}

resource "aws_vpc_security_group_ingress_rule" "redis_from_vpc" {
  security_group_id = aws_security_group.redis.id
  description       = "Redis from VPC CIDR"
  cidr_ipv4         = aws_vpc.this.cidr_block
  from_port         = 6379
  to_port           = 6379
  ip_protocol       = "tcp"
}

# ------------------------------------------------------------------
# Encryption at rest: customer-managed KMS key with rotation
# ------------------------------------------------------------------
resource "aws_kms_key" "redis" {
  description             = "KMS key for ElastiCache at-rest encryption (${local.name_prefix})"
  enable_key_rotation     = true
  deletion_window_in_days = 30

  tags = {
    Name = "${local.name_prefix}-kms"
  }
}

resource "aws_kms_alias" "redis" {
  name          = "alias/${local.name_prefix}-redis"
  target_key_id = aws_kms_key.redis.key_id
}

# ------------------------------------------------------------------
# Auth token for encryption-in-transit clients
# ------------------------------------------------------------------
resource "random_password" "auth_token" {
  length  = 64
  special = false
}

# ------------------------------------------------------------------
# Parameter group
# ------------------------------------------------------------------
resource "aws_elasticache_parameter_group" "this" {
  name        = "${local.name_prefix}-params"
  family      = "redis7"
  description = "Parameter group for ${local.name_prefix}"
}

# ------------------------------------------------------------------
# Redis replication group: 1 primary + 1 replica across two AZs
# ------------------------------------------------------------------
resource "aws_elasticache_replication_group" "this" {
  replication_group_id = "${local.name_prefix}-rg"
  description          = "Redis replication group with one replica"

  engine               = "redis"
  engine_version       = "7.1"
  node_type            = "cache.t4g.small"
  port                 = 6379
  parameter_group_name = aws_elasticache_parameter_group.this.name

  num_cache_clusters         = 2
  automatic_failover_enabled = true
  multi_az_enabled           = true

  subnet_group_name  = aws_elasticache_subnet_group.this.name
  security_group_ids = [aws_security_group.redis.id]

  at_rest_encryption_enabled = true
  kms_key_id                 = aws_kms_key.redis.arn

  transit_encryption_enabled = true
  auth_token                 = random_password.auth_token.result

  auto_minor_version_upgrade = true
  apply_immediately          = false

  snapshot_retention_limit = 7
  snapshot_window          = "18:00-19:00"
  maintenance_window       = "sun:19:00-sun:20:00"

  tags = {
    Name = "${local.name_prefix}-rg"
  }
}
