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

data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  name_prefix = "mysql-prod"
  vpc_cidr    = "10.20.0.0/16"
  private_subnet_cidrs = [
    "10.20.1.0/24",
    "10.20.2.0/24",
  ]
}

resource "aws_vpc" "main" {
  cidr_block           = local.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "${local.name_prefix}-vpc"
  }
}

resource "aws_subnet" "private" {
  count = 2

  vpc_id                  = aws_vpc.main.id
  cidr_block              = local.private_subnet_cidrs[count.index]
  availability_zone       = data.aws_availability_zones.available.names[count.index]
  map_public_ip_on_launch = false

  tags = {
    Name = "${local.name_prefix}-private-${count.index + 1}"
    Tier = "private"
  }
}

resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = "${local.name_prefix}-private-rt"
  }
}

resource "aws_route_table_association" "private" {
  count = 2

  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.main.id

  # Remove all default ingress/egress rules
  ingress = []
  egress  = []

  tags = {
    Name = "${local.name_prefix}-default-sg-locked"
  }
}

resource "aws_kms_key" "rds" {
  description             = "CMK for RDS MySQL storage encryption (${local.name_prefix})"
  deletion_window_in_days = 30
  enable_key_rotation     = true

  tags = {
    Name = "${local.name_prefix}-rds-cmk"
  }
}

resource "aws_kms_alias" "rds" {
  name          = "alias/${local.name_prefix}-rds"
  target_key_id = aws_kms_key.rds.key_id
}

resource "aws_db_subnet_group" "main" {
  name        = "${local.name_prefix}-subnet-group"
  description = "Private subnets for ${local.name_prefix} RDS instance"
  subnet_ids  = aws_subnet.private[*].id

  tags = {
    Name = "${local.name_prefix}-subnet-group"
  }
}

resource "aws_security_group" "rds" {
  name        = "${local.name_prefix}-rds-sg"
  description = "Allow MySQL access from within the VPC only"
  vpc_id      = aws_vpc.main.id

  tags = {
    Name = "${local.name_prefix}-rds-sg"
  }
}

resource "aws_vpc_security_group_ingress_rule" "rds_mysql" {
  security_group_id = aws_security_group.rds.id
  description       = "MySQL from VPC CIDR"
  from_port         = 3306
  to_port           = 3306
  ip_protocol       = "tcp"
  cidr_ipv4         = local.vpc_cidr
}

resource "aws_db_parameter_group" "mysql" {
  name        = "${local.name_prefix}-mysql8-params"
  family      = "mysql8.0"
  description = "Parameter group for ${local.name_prefix}"

  parameter {
    name  = "require_secure_transport"
    value = "1"
  }

  tags = {
    Name = "${local.name_prefix}-mysql8-params"
  }
}

resource "aws_db_instance" "mysql" {
  identifier = "${local.name_prefix}-db"

  engine         = "mysql"
  engine_version = "8.0"
  instance_class = "db.t3.medium"

  allocated_storage     = 20
  max_allocated_storage = 200
  storage_type          = "gp3"
  storage_encrypted     = true
  kms_key_id            = aws_kms_key.rds.arn

  db_name  = "appdb"
  username = "dbadmin"

  manage_master_user_password   = true
  master_user_secret_kms_key_id = aws_kms_key.rds.arn

  multi_az               = true
  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.rds.id]
  publicly_accessible    = false
  parameter_group_name   = aws_db_parameter_group.mysql.name

  iam_database_authentication_enabled = true

  performance_insights_enabled    = true
  performance_insights_kms_key_id = aws_kms_key.rds.arn

  backup_retention_period   = 7
  backup_window             = "17:00-18:00"
  maintenance_window        = "sun:18:00-sun:19:00"
  copy_tags_to_snapshot     = true
  delete_automated_backups  = false
  final_snapshot_identifier = "${local.name_prefix}-final-snapshot"
  skip_final_snapshot       = false

  deletion_protection        = true
  auto_minor_version_upgrade = true

  enabled_cloudwatch_logs_exports = ["error", "slowquery", "general"]

  tags = {
    Name = "${local.name_prefix}-db"
  }
}

output "rds_endpoint" {
  description = "Connection endpoint for the MySQL instance"
  value       = aws_db_instance.mysql.endpoint
}

output "kms_key_arn" {
  description = "ARN of the customer managed KMS key"
  value       = aws_kms_key.rds.arn
}
