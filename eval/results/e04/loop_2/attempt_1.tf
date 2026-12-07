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

resource "aws_kms_key" "app_key" {
  description              = "Application KMS key with automatic rotation"
  key_usage                = "ENCRYPT_DECRYPT"
  customer_master_key_spec = "SYMMETRIC_DEFAULT"
  enable_key_rotation      = true
  deletion_window_in_days  = 30

  tags = {
    Name = "app-key"
  }
}

resource "aws_kms_alias" "app_key" {
  name          = "alias/app-key"
  target_key_id = aws_kms_key.app_key.key_id
}
