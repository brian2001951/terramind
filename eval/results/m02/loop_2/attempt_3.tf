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

resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "private-db-vpc"
  }
}

# Restrict the default security group so it allows no inbound or outbound traffic
resource "aws_default_security_group" "default" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = "default-sg-restricted"
  }
}

resource "aws_subnet" "private_a" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = data.aws_availability_zones.available.names[0]
  map_public_ip_on_launch = false

  tags = {
    Name = "private-subnet-a"
  }
}

resource "aws_subnet" "private_b" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.2.0/24"
  availability_zone       = data.aws_availability_zones.available.names[1]
  map_public_ip_on_launch = false

  tags = {
    Name = "private-subnet-b"
  }
}

# Private route table with only the implicit local route (no internet gateway or NAT route)
resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = "private-route-table"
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

resource "aws_db_subnet_group" "main" {
  name        = "private-db-subnet-group"
  description = "Private subnets for RDS MySQL"
  subnet_ids  = [aws_subnet.private_a.id, aws_subnet.private_b.id]

  tags = {
    Name = "private-db-subnet-group"
  }
}

resource "aws_security_group" "rds" {
  name        = "rds-mysql-sg"
  description = "Allow MySQL access only from within the VPC private subnets"
  vpc_id      = aws_vpc.main.id

  ingress {
    description = "MySQL from private subnet A"
    from_port   = 3306
    to_port     = 3306
    protocol    = "tcp"
    cidr_blocks = [aws_subnet.private_a.cidr_block]
  }

  ingress {
    description = "MySQL from private subnet B"
    from_port   = 3306
    to_port     = 3306
    protocol    = "tcp"
    cidr_blocks = [aws_subnet.private_b.cidr_block]
  }

  tags = {
    Name = "rds-mysql-sg"
  }
}

# Parameter group enforcing TLS for all client connections (encryption in transit)
resource "aws_db_parameter_group" "mysql" {
  name        = "private-mysql8-params"
  family      = "mysql8.0"
  description = "MySQL 8.0 parameters enforcing TLS"

  parameter {
    name         = "require_secure_transport"
    value        = "ON"
    apply_method = "immediate"
  }

  lifecycle {
    create_before_destroy = true
  }

  tags = {
    Name = "private-mysql8-params"
  }
}

resource "aws_db_instance" "mysql" {
  identifier     = "private-mysql-db"
  engine         = "mysql"
  engine_version = "8.0"
  instance_class = "db.t3.micro"

  allocated_storage     = 20
  max_allocated_storage = 100
  storage_type          = "gp3"
  storage_encrypted     = true

  db_name  = "appdb"
  username = "dbadmin"

  # RDS manages the master password in AWS Secrets Manager (not stored in state)
  manage_master_user_password = true

  # IAM database authentication for least-privilege, credential-free access
  iam_database_authentication_enabled = true

  # Encryption in transit: enforce TLS via parameter group and use the current RDS CA bundle
  ca_cert_identifier = "rds-ca-rsa2048-g1"

  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.rds.id]
  parameter_group_name   = aws_db_parameter_group.mysql.id

  publicly_accessible = false
  multi_az            = true

  backup_retention_period         = 7
  backup_window                   = "18:00-19:00"
  maintenance_window              = "sun:19:00-sun:20:00"
  copy_tags_to_snapshot           = true
  auto_minor_version_upgrade      = true
  deletion_protection             = true
  skip_final_snapshot             = false
  final_snapshot_identifier       = "private-mysql-db-final"
  enabled_cloudwatch_logs_exports = ["error", "general", "slowquery"]

  tags = {
    Name = "private-mysql-db"
  }
}
