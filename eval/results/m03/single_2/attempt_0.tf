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
  name               = "app-config-reader-role"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json
  description        = "EC2 role with read-only access to the app-config-bucket S3 bucket"
}

data "aws_iam_policy_document" "app_config_s3_read_only" {
  statement {
    sid    = "ListAppConfigBucket"
    effect = "Allow"
    actions = [
      "s3:ListBucket",
      "s3:GetBucketLocation",
    ]
    resources = [
      "arn:aws:s3:::app-config-bucket",
    ]
  }

  statement {
    sid    = "ReadAppConfigObjects"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:GetObjectVersion",
    ]
    resources = [
      "arn:aws:s3:::app-config-bucket/*",
    ]
  }
}

resource "aws_iam_role_policy" "app_config_s3_read_only" {
  name   = "app-config-s3-read-only"
  role   = aws_iam_role.app_config_reader.id
  policy = data.aws_iam_policy_document.app_config_s3_read_only.json
}

resource "aws_iam_instance_profile" "app_config_reader" {
  name = "app-config-reader-instance-profile"
  role = aws_iam_role.app_config_reader.name
}

output "instance_profile_name" {
  description = "Name of the instance profile to attach to EC2 instances"
  value       = aws_iam_instance_profile.app_config_reader.name
}

output "role_arn" {
  description = "ARN of the IAM role"
  value       = aws_iam_role.app_config_reader.arn
}
