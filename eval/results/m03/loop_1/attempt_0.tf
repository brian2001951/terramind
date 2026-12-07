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
  description        = "EC2 role with read-only access to the app-config-bucket S3 bucket"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json

  tags = {
    ManagedBy = "terraform"
  }
}

data "aws_iam_policy_document" "app_config_s3_read_only" {
  statement {
    sid    = "AllowListAppConfigBucket"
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
    sid    = "AllowReadAppConfigObjects"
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

resource "aws_iam_policy" "app_config_s3_read_only" {
  name        = "app-config-s3-read-only"
  description = "Read-only access to the app-config-bucket S3 bucket"
  policy      = data.aws_iam_policy_document.app_config_s3_read_only.json

  tags = {
    ManagedBy = "terraform"
  }
}

resource "aws_iam_role_policy_attachment" "app_config_s3_read_only" {
  role       = aws_iam_role.app_config_reader.name
  policy_arn = aws_iam_policy.app_config_s3_read_only.arn
}

resource "aws_iam_instance_profile" "app_config_reader" {
  name = "app-config-reader-profile"
  role = aws_iam_role.app_config_reader.name

  tags = {
    ManagedBy = "terraform"
  }
}
