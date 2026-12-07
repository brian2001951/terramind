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

  default_tags {
    tags = {
      Project   = "private-rds"
      ManagedBy = "terraform"
    }
  }
}

data "aws_availability_zones" "available" {
  state = "available"
}

resource "aws_vpc" "main" {
  cidr_block           = "10.0.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = {
    Name = "private-rds-vpc"
  }
}

resource "aws_subnet" "private_a" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.1.0/24"
  availability_zone       = data.aws_availability_zones.available.names[0]
  map_public_ip_on_launch = false

  tags = {
    Name = "private-rds-subnet-a"
    Tier = "private"
  }
}

resource "aws_subnet" "private_b" {
  vpc_id                  = aws_vpc.main.id
  cidr_block              = "10.0.2.0/24"
  availability_zone       = data.aws_availability_zones.available.names[1]
  map_public_ip_on_launch = false

  tags = {
    Name = "private-rds-subnet-b"
    Tier = "private"
  }
}

# Private route table with no internet gateway or NAT route
resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id

  tags = {
    Name = "private-rds-rt"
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

# Default VPC security group is left untouched; this dedicated group is used instead
resource "aws_security_group" "rds" {
  name        = "private-rds-mysql-sg"
  description = "Allow MySQL access from inside the VPC only"
  vpc_id      = aws_vpc.main.id

  # Explicit egress block omitted: no outbound traffic is permitted from the DB security group

  tags = {
    Name = "private-rds-mysql-sg"
  }
}

resource "aws_vpc_security_group_ingress_rule" "mysql_from_vpc" {
  security_group_id = aws_security_group.rds.id
  description       = "MySQL from within the VPC"
  cidr_ipv4         = aws_vpc.main.cidr_block
  from_port         = 3306
  to_port           = 3306
  ip_protocol       = "tcp"
}

resource "aws_db_subnet_group" "main" {
  name        = "private-rds-subnet-group"
  description = "Private subnets for RDS MySQL"
  subnet_ids  = [aws_subnet.private_a.id, aws_subnet.private_b.id]

  tags = {
    Name = "private-rds-subnet-group"
  }
}

resource "aws_db_instance" "mysql" {
  identifier     = "private-rds-mysql"
  engine         = "mysql"
  engine_version = "8.0"
  instance_class = "db.t3.micro"

  allocated_storage     = 20
  max_allocated_storage = 100
  storage_type          = "gp3"
  storage_encrypted     = true

  db_name  = "appdb"
  username = "dbadmin"

  # Password is generated and stored in AWS Secrets Manager, never in Terraform state as plaintext
  manage_master_user_password = true

  iam_database_authentication_enabled = true

  db_subnet_group_name   = aws_db_subnet_group.main.name
  vpc_security_group_ids = [aws_security_group.rds.id]
  publicly_accessible    = false
  multi_az               = false

  backup_retention_period = 7
  backup_window           = "18:00-19:00"
  maintenance_window      = "sun:19:00-sun:20:00"
  copy_tags_to_snapshot   = true

  auto_minor_version_upgrade = true
  deletion_protection        = true

  skip_final_snapshot       = false
  final_snapshot_identifier = "private-rds-mysql-final"

  enabled_cloudwatch_logs_exports = ["error", "slowquery"]

  tags = {
    Name = "private-rds-mysql"
  }
}
