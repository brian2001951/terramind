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
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }
}

provider "aws" {
  region = "ap-northeast-2"
}

data "aws_availability_zones" "available" {
  state = "available"
}

data "aws_region" "current" {}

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

  # Interface endpoints the rotation Lambda needs to reach AWS APIs privately.
  interface_endpoints = toset(["secretsmanager", "elasticache", "kms", "logs"])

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

# Client security group: attached to the rotation Lambda (the in-VPC consumer
# that validates new AUTH tokens) and available for application workloads.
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

# Client egress: Redis (for AUTH token validation) and VPC interface endpoints (AWS APIs).
resource "aws_vpc_security_group_egress_rule" "client_to_redis" {
  security_group_id            = aws_security_group.redis_client.id
  referenced_security_group_id = aws_security_group.redis.id
  from_port                    = local.redis_port
  to_port                      = local.redis_port
  ip_protocol                  = "tcp"
  description                  = "Redis TLS/AUTH to replication group"
}

# Security group for interface VPC endpoints: HTTPS only, from approved clients.
resource "aws_security_group" "vpce" {
  name        = "${local.name_prefix}-vpce"
  description = "Allow HTTPS to interface VPC endpoints from redis client security group only"
  vpc_id      = aws_vpc.this.id

  tags = merge(local.tags, {
    Name = "${local.name_prefix}-vpce-sg"
  })
}

resource "aws_vpc_security_group_ingress_rule" "vpce_from_client" {
  security_group_id            = aws_security_group.vpce.id
  referenced_security_group_id = aws_security_group.redis_client.id
  from_port                    = 443
  to_port                      = 443
  ip_protocol                  = "tcp"
  description                  = "HTTPS from approved client security group only"
}

resource "aws_vpc_security_group_egress_rule" "client_to_vpce" {
  security_group_id            = aws_security_group.redis_client.id
  referenced_security_group_id = aws_security_group.vpce.id
  from_port                    = 443
  to_port                      = 443
  ip_protocol                  = "tcp"
  description                  = "HTTPS to interface VPC endpoints"
}

# ---------------------------------------------------------------------------
# Interface VPC endpoints for private AWS API access
# ---------------------------------------------------------------------------

resource "aws_vpc_endpoint" "interface" {
  for_each = local.interface_endpoints

  vpc_id              = aws_vpc.this.id
  service_name        = "com.amazonaws.${data.aws_region.current.name}.${each.key}"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = [for s in aws_subnet.private : s.id]
  security_group_ids  = [aws_security_group.vpce.id]
  private_dns_enabled = true

  tags = merge(local.tags, {
    Name = "${local.name_prefix}-vpce-${each.key}"
  })
}

# ---------------------------------------------------------------------------
# Encryption key and auth token
# ---------------------------------------------------------------------------

resource "aws_kms_key" "redis" {
  description             = "${local.name_prefix} ElastiCache at-rest encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30

  tags = merge(local.tags, {
    Name = "${local.name_prefix}-redis-kms"
  })
}

resource "aws_kms_alias" "redis" {
  name          = "alias/${local.name_prefix}-redis"
  target_key_id = aws_kms_key.redis.key_id
}

resource "random_password" "redis_auth" {
  length  = 32
  special = false
}

# ---------------------------------------------------------------------------
# ElastiCache Redis replication group: one primary + one replica
# ---------------------------------------------------------------------------

resource "aws_elasticache_subnet_group" "redis" {
  name        = "${local.name_prefix}-redis-subnets"
  description = "Private subnets for ${local.name_prefix} Redis replication group"
  subnet_ids  = [for s in aws_subnet.private : s.id]

  tags = merge(local.tags, {
    Name = "${local.name_prefix}-redis-subnet-group"
  })
}

resource "aws_elasticache_replication_group" "redis" {
  replication_group_id       = "${local.name_prefix}-rg"
  description                = "${local.name_prefix} Redis replication group with one replica"
  engine                     = "redis"
  engine_version             = "7.1"
  node_type                  = "cache.t4g.micro"
  port                       = local.redis_port
  num_cache_clusters         = 2
  automatic_failover_enabled = true
  multi_az_enabled           = true

  subnet_group_name  = aws_elasticache_subnet_group.redis.name
  security_group_ids = [aws_security_group.redis.id]

  at_rest_encryption_enabled = true
  kms_key_id                 = aws_kms_key.redis.arn

  transit_encryption_enabled = true
  auth_token                 = random_password.redis_auth.result

  snapshot_retention_limit   = 7
  auto_minor_version_upgrade = true

  tags = merge(local.tags, {
    Name = "${local.name_prefix}-rg"
  })
}
