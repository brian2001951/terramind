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

provider "aws" {
  alias  = "tokyo"
  region = "ap-northeast-1"
}

variable "db_username" {
  description = "Master username"
  type        = string
  default     = "admin"
}

resource "aws_vpc" "main" {
  cidr_block           = "10.30.0.0/16"
  enable_dns_hostnames = true
  tags                 = { Name = "rds-ha-vpc" }
}

resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.main.id
}

resource "aws_subnet" "db" {
  count             = 2
  vpc_id            = aws_vpc.main.id
  cidr_block        = cidrsubnet(aws_vpc.main.cidr_block, 8, count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
}

resource "aws_db_subnet_group" "main" {
  name       = "rds-ha"
  subnet_ids = aws_subnet.db[*].id
}

resource "aws_security_group" "db" {
  name        = "rds-ha-sg"
  description = "MySQL from inside the VPC only"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "MySQL from VPC"
    from_port   = 3306
    to_port     = 3306
    protocol    = "tcp"
    cidr_blocks = [aws_vpc.main.cidr_block]
  }
}

resource "aws_kms_key" "rds" {
  description         = "RDS storage encryption (primary region)"
  enable_key_rotation = true
}

resource "aws_kms_key" "rds_tokyo" {
  provider            = aws.tokyo
  description         = "RDS replica and backup encryption (ap-northeast-1)"
  enable_key_rotation = true
}

resource "aws_db_parameter_group" "mysql" {
  name   = "rds-ha-mysql80"
  family = "mysql8.0"

  parameter {
    name  = "general_log"
    value = "1"
  }
  parameter {
    name  = "slow_query_log"
    value = "1"
  }
  parameter {
    name  = "require_secure_transport"
    value = "ON"
  }
}

resource "aws_db_instance" "primary" {
  identifier                          = "rds-ha-primary"
  engine                              = "mysql"
  engine_version                      = "8.0"
  instance_class                      = "db.t3.medium"
  allocated_storage                   = 50
  storage_type                        = "gp3"
  storage_encrypted                   = true
  kms_key_id                          = aws_kms_key.rds.arn
  username                            = var.db_username
  manage_master_user_password         = true
  db_subnet_group_name                = aws_db_subnet_group.main.name
  vpc_security_group_ids              = [aws_security_group.db.id]
  parameter_group_name                = aws_db_parameter_group.mysql.name
  multi_az                            = true
  publicly_accessible                 = false
  backup_retention_period             = 14
  deletion_protection                 = true
  copy_tags_to_snapshot               = true
  auto_minor_version_upgrade          = true
  iam_database_authentication_enabled = true
  performance_insights_enabled        = true
  performance_insights_kms_key_id     = aws_kms_key.rds.arn
  enabled_cloudwatch_logs_exports     = ["error", "general", "slowquery"]
  skip_final_snapshot                 = false
  final_snapshot_identifier           = "rds-ha-primary-final"
}

resource "aws_db_instance" "replica_tokyo" {
  provider                            = aws.tokyo
  identifier                          = "rds-ha-replica-tokyo"
  replicate_source_db                 = aws_db_instance.primary.arn
  instance_class                      = "db.t3.medium"
  storage_encrypted                   = true
  kms_key_id                          = aws_kms_key.rds_tokyo.arn
  publicly_accessible                 = false
  multi_az                            = true
  deletion_protection                 = true
  copy_tags_to_snapshot               = true
  auto_minor_version_upgrade          = true
  iam_database_authentication_enabled = true
  performance_insights_enabled        = true
  performance_insights_kms_key_id     = aws_kms_key.rds_tokyo.arn
  enabled_cloudwatch_logs_exports     = ["error", "general", "slowquery"]
  skip_final_snapshot                 = true
}

resource "aws_db_instance_automated_backups_replication" "tokyo" {
  provider               = aws.tokyo
  source_db_instance_arn = aws_db_instance.primary.arn
  kms_key_id             = aws_kms_key.rds_tokyo.arn
  retention_period       = 14
}

output "primary_endpoint" {
  value = aws_db_instance.primary.endpoint
}

output "replica_endpoint" {
  value = aws_db_instance.replica_tokyo.endpoint
}
