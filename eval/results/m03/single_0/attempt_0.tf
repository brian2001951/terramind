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

locals {
  app_config_bucket_name = "app-config-bucket"
}

data "aws_iam_policy_document" "ec2_assume_role" {
  statement {
    sid     = "AllowEC2AssumeRole"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "app_config_reader" {
  name                 = "app-config-reader-role"
  description          = "EC2 role with read-only access to the app-config-bucket S3 bucket"
  assume_role_policy   = data.aws_iam_policy_document.ec2_assume_role.json
  max_session_duration = 3600
  force_detach_policies = true

  tags = {
    Name = "app-config-reader-role"
  }
}

data "aws_iam_policy_document" "app_config_read_only" {
  statement {
    sid    = "AllowListAppConfigBucket"
    effect = "Allow"
    actions = [
      "s3:ListBucket",
      "s3:GetBucketLocation",
    ]
    resources = [
      "arn:aws:s3:::${local.app_config_bucket_name}",
    ]
  }

  statement {
    sid    = "AllowReadAppConfigObjects"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:GetObjectVersion",
    ]
    resources = [
      "arn:aws:s3:::${local.app_config_bucket_name}/*",
    ]
  }
}

resource "aws_iam_role_policy" "app_config_read_only" {
  name   = "app-config-bucket-read-only"
  role   = aws_iam_role.app_config_reader.id
  policy = data.aws_iam_policy_document.app_config_read_only.json
}

resource "aws_iam_instance_profile" "app_config_reader" {
  name = "app-config-reader-instance-profile"
  role = aws_iam_role.app_config_reader.name

  tags = {
    Name = "app-config-reader-instance-profile"
  }
}

output "app_config_reader_role_arn" {
  description = "ARN of the IAM role assumable by EC2"
  value       = aws_iam_role.app_config_reader.arn
}

output "app_config_reader_instance_profile_name" {
  description = "Name of the instance profile to attach to EC2 instances"
  value       = aws_iam_instance_profile.app_config_reader.name
}
