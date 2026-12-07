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

data "aws_caller_identity" "current" {}

data "aws_instances" "web" {
  filter {
    name   = "tag:Name"
    values = ["web"]
  }

  instance_state_names = ["running"]
}

resource "aws_kms_key" "ops_alerts" {
  description             = "KMS key for ops-alerts SNS topic"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

data "aws_iam_policy_document" "ops_alerts_kms" {
  statement {
    sid    = "EnableRootAccountKeyAdministration"
    effect = "Allow"
    actions = [
      "kms:CancelKeyDeletion",
      "kms:DescribeKey",
      "kms:DisableKey",
      "kms:EnableKey",
      "kms:GetKeyPolicy",
      "kms:GetKeyRotationStatus",
      "kms:ListResourceTags",
      "kms:PutKeyPolicy",
      "kms:ScheduleKeyDeletion",
      "kms:TagResource",
      "kms:UntagResource",
      "kms:UpdateKeyDescription"
    ]
    resources = [aws_kms_key.ops_alerts.arn]

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }

  statement {
    sid    = "AllowCloudWatchAlarmsToUseKey"
    effect = "Allow"
    actions = [
      "kms:Decrypt",
      "kms:GenerateDataKey"
    ]
    resources = [aws_kms_key.ops_alerts.arn]

    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    condition {
      test     = "ArnLike"
      variable = "aws:SourceArn"
      values   = ["arn:aws:cloudwatch:ap-northeast-2:${data.aws_caller_identity.current.account_id}:alarm:*"]
    }
  }
}

resource "aws_kms_key_policy" "ops_alerts" {
  key_id = aws_kms_key.ops_alerts.id
  policy = data.aws_iam_policy_document.ops_alerts_kms.json
}

resource "aws_kms_alias" "ops_alerts" {
  name          = "alias/ops-alerts-sns"
  target_key_id = aws_kms_key.ops_alerts.key_id
}

resource "aws_sns_topic" "ops_alerts" {
  name              = "ops-alerts"
  kms_master_key_id = aws_kms_key.ops_alerts.arn
}

resource "aws_cloudwatch_metric_alarm" "web_cpu_high" {
  for_each = toset(data.aws_instances.web.ids)

  alarm_name          = "web-cpu-high-${each.value}"
  alarm_description   = "Average CPU of EC2 instance ${each.value} (Name=web) exceeded 80% for 10 minutes."
  namespace           = "AWS/EC2"
  metric_name         = "CPUUtilization"
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  threshold           = 80
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "missing"

  dimensions = {
    InstanceId = each.value
  }

  alarm_actions = [aws_sns_topic.ops_alerts.arn]
}
