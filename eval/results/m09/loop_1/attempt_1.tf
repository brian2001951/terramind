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

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  name_prefix = "redis-demo"
  vpc_cidr    = "10.20.0.0/16"
  redis_port  = 6379

  private_subnets = {
    "a" = {
      cidr = "10.20.1.0/24"
      az   = data.aws_availability_zones.available.names[0]
    }
    "c" = {
      cidr = "10.20.2.0/24"
      az   = data.aws_availability_zones.available.names[1]
    }
  }

  tags = {
    Project   = local.name_prefix
    ManagedBy = "terraform"
  }
}

# ---------------------------------------------------------------------------
# Networking: new VPC with two private subnets in different AZs
# ---------------------------------------------------------------------------

resource "aws_vpc" "this" {
  cidr_block           = local.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = merge(local.tags, {
    Name = "${local.name_prefix}-vpc"
  })
}

# Lock down the default security group so it cannot be used accidentally.
resource "aws_default_security_group" "this" {
  vpc_id = aws_vpc.this.id

  tags = merge(local.tags, {
    Name = "${local.name_prefix}-default-sg-locked"
  })
}

resource "aws_subnet" "private" {
  for_each = local.private_subnets

  vpc_id                  = aws_vpc.this.id
  cidr_block              = each.value.cidr
  availability_zone       = each.value.az
  map_public_ip_on_launch = false

  tags = merge(local.tags, {
    Name = "${local.name_prefix}-private-${each.key}"
    Tier = "private"
  })
}

# Private route table with no internet route (no IGW, no NAT).
resource "aws_route_table" "private" {
  vpc_id = aws_vpc.this.id

  tags = merge(local.tags, {
    Name = "${local.name_prefix}-private-rt"
  })
}

resource "aws_route_table_association" "private" {
  for_each = aws_subnet.private

  subnet_id      = each.value.id
  route_table_id = aws_route_table.private.id
}

# ---------------------------------------------------------------------------
# Security groups
# ---------------------------------------------------------------------------

# Client security group: attach this to application workloads that need Redis.
resource "aws_security_group" "redis_client" {
  name        = "${local.name_prefix}-redis-client"
  description = "Attach to workloads that need to connect to the Redis replication group"
  vpc_id      = aws_vpc.this.id

  tags = merge(local.tags, {
    Name = "${local.name_prefix}-redis-client-sg"
  })
}

resource "aws_security_group" "redis" {
  name        = "${local.name_prefix}-redis"
  description = "Allow Redis TLS port access only from redis client security group"
  vpc_id      = aws_vpc.this.id

  tags = merge(local.tags, {
    Name = "${local.name_prefix}-redis-sg"
  })
}

resource "aws_vpc_security_group_ingress_rule" "redis_from_client" {
  security_group_id            = aws_security_group.redis.id
  referenced_security_group_id = aws_security_group.redis_client.id
  from_port                    = local.redis_port
  to_port                      = local.redis_port
  ip_protocol                  = "tcp"
  description                  = "Redis from approved client security group only"
}

# Replication group only needs to reach AWS services within the VPC; no egress
# to the internet is required for Redis itself.
resource "aws_vpc_security_group_egress_rule" "redis_vpc_only" {
  security_group_id = aws_security_group.redis.id
  cidr_ipv4         = local.vpc_cidr
  from_port         = 0
  to_port           = 65535
  ip_protocol       = "tcp"
  description       = "Return and intra-VPC traffic only"
}

# ---------------------------------------------------------------------------
# Encryption keys and auth token
# ---------------------------------------------------------------------------

data "aws_caller_identity" "current" {}

resource "aws_kms_key" "redis" {
  description             = "CMK for ElastiCache at-rest encryption (${local.name_prefix})"
  enable_key_rotation     = true
  deletion_window_in_days = 30

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EnableIAMUserPermissions"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      }
    ]
  })

  tags = local.tags
}

resource "aws_kms_alias" "redis" {
  name          = "alias/${local.name_prefix}-redis"
  target_key_id = aws_kms_key.redis.key_id
}

# Auth token required when transit encryption is enabled. Redis AUTH tokens
# allow 16-128 printable characters excluding @ " / and space.
resource "random_password" "auth_token" {
  length           = 64
  special          = true
  override_special = "!#$%&*()-_=+[]{}<>:?"
}

resource "aws_secretsmanager_secret" "auth_token" {
  name                    = "${local.name_prefix}/redis/auth-token"
  kms_key_id              = aws_kms_key.redis.arn
  recovery_window_in_days = 7

  tags = local.tags
}

resource "aws_secretsmanager_secret_version" "auth_token" {
  secret_id     = aws_secretsmanager_secret.auth_token.id
  secret_string = random_password.auth_token.result
}

# ---------------------------------------------------------------------------
# ElastiCache
# ---------------------------------------------------------------------------

resource "aws_elasticache_subnet_group" "this" {
  name        = "${local.name_prefix}-subnet-group"
  description = "Private subnets for ${local.name_prefix} Redis"
  subnet_ids  = [for s in aws_subnet.private : s.id]

  tags = local.tags
}

# Custom parameter group (the default.redis7 group cannot be edited).
resource "aws_elasticache_parameter_group" "this" {
  name        = "${local.name_prefix}-redis7-params"
  family      = "redis7"
  description = "Custom parameter group for ${local.name_prefix} Redis"

  tags = local.tags
}

resource "aws_elasticache_replication_group" "this" {
  replication_group_id = "${local.name_prefix}-rg"
  description          = "Redis replication group with one replica"
  engine               = "redis"
  engine_version       = "7.1"
  node_type            = "cache.t4g.micro"
  port                 = local.redis_port
  parameter_group_name = aws_elasticache_parameter_group.this.name
  subnet_group_name    = aws_elasticache_subnet_group.this.name
  security_group_ids   = [aws_security_group.redis.id]

  # One primary + one replica.
  num_cache_clusters         = 2
  automatic_failover_enabled = true
  multi_az_enabled           = true

  # Encryption in transit and at rest.
  transit_encryption_enabled = true
  auth_token                 = random_password.auth_token.result
  at_rest_encryption_enabled = true
  kms_key_id                 = aws_kms_key.redis.arn

  auto_minor_version_upgrade = true
  apply_immediately          = false

  snapshot_retention_limit = 7
  snapshot_window          = "18:00-19:00"
  maintenance_window       = "sun:19:00-sun:20:00"

  tags = local.tags
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------

output "vpc_id" {
  description = "ID of the VPC"
  value       = aws_vpc.this.id
}

output "private_subnet_ids" {
  description = "IDs of the private subnets"
  value       = [for s in aws_subnet.private : s.id]
}

output "redis_client_security_group_id" {
  description = "Attach this security group to workloads that need Redis access"
  value       = aws_security_group.redis_client.id
}

output "redis_primary_endpoint_address" {
  description = "Primary endpoint address (TLS)"
  value       = aws_elasticache_replication_group.this.primary_endpoint_address
}

output "redis_reader_endpoint_address" {
  description = "Reader endpoint address (TLS)"
  value       = aws_elasticache_replication_group.this.reader_endpoint_address
}

output "redis_auth_token_secret_arn" {
  description = "Secrets Manager ARN holding the Redis AUTH token"
  value       = aws_secretsmanager_secret.auth_token.arn
}
