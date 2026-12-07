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


resource "aws_kms_key" "fw" {
  description             = "Network Firewall encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_vpc" "web" {
  cidr_block           = "10.26.0.0/16"
  enable_dns_hostnames = true
  tags                 = { Name = "nfw-basic" }
}

resource "aws_default_security_group" "web" {
  vpc_id = aws_vpc.web.id
}

resource "aws_internet_gateway" "web" {
  vpc_id = aws_vpc.web.id
}

resource "aws_subnet" "firewall" {
  vpc_id            = aws_vpc.web.id
  cidr_block        = "10.26.0.0/24"
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "firewall" }
}

resource "aws_subnet" "protected" {
  vpc_id            = aws_vpc.web.id
  cidr_block        = "10.26.1.0/24"
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "protected-web" }
}

# IGW edge association: 들어오는 트래픽을 방화벽 엔드포인트로
resource "aws_route_table" "igw_edge" {
  vpc_id = aws_vpc.web.id
}

resource "aws_route" "igw_to_fw" {
  route_table_id         = aws_route_table.igw_edge.id
  destination_cidr_block = aws_subnet.protected.cidr_block
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "igw_edge" {
  gateway_id     = aws_internet_gateway.web.id
  route_table_id = aws_route_table.igw_edge.id
}

resource "aws_route_table" "firewall" {
  vpc_id = aws_vpc.web.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.web.id
  }
}

resource "aws_route_table_association" "firewall" {
  subnet_id      = aws_subnet.firewall.id
  route_table_id = aws_route_table.firewall.id
}

resource "aws_route_table" "protected" {
  vpc_id = aws_vpc.web.id
}

resource "aws_route" "protected_default" {
  route_table_id         = aws_route_table.protected.id
  destination_cidr_block = "0.0.0.0/0"
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "protected" {
  subnet_id      = aws_subnet.protected.id
  route_table_id = aws_route_table.protected.id
}

resource "aws_networkfirewall_rule_group" "fw_ips" {
  name     = "fw-ips"
  type     = "STATEFUL"
  capacity = 100

  rule_group {
    stateful_rule_options {
      rule_order = "STRICT_ORDER"
    }
    rules_source {
      rules_string = <<-EOT
        pass tcp any any -> 10.26.1.0/24 80 (msg:"allow http to web"; flow:to_server; sid:1001; rev:1;)
        pass tcp any any -> 10.26.1.0/24 443 (msg:"allow https to web"; flow:to_server; sid:1002; rev:1;)
      EOT
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.fw.arn
  }
}

resource "aws_networkfirewall_firewall_policy" "fw" {
  name = "fw-policy"

  firewall_policy {
    stateless_default_actions          = ["aws:forward_to_sfe"]
    stateless_fragment_default_actions = ["aws:forward_to_sfe"]
    stateful_default_actions = ["aws:drop_established", "aws:alert_established"]
    stateful_engine_options {
      rule_order = "STRICT_ORDER"
    }
    stateful_rule_group_reference {
      priority     = 1
      resource_arn = aws_networkfirewall_rule_group.fw_ips.arn
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.fw.arn
  }
}

resource "aws_networkfirewall_firewall" "fw" {
  name                = "fw-fw"
  firewall_policy_arn = aws_networkfirewall_firewall_policy.fw.arn
  vpc_id              = aws_vpc.web.id
  delete_protection   = true

  subnet_mapping {
    subnet_id = aws_subnet.firewall.id
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.fw.arn
  }
}

resource "aws_cloudwatch_log_group" "fw_fw" {
  name              = "/network-firewall/fw"
  retention_in_days = 365
}

resource "aws_networkfirewall_logging_configuration" "fw" {
  firewall_arn = aws_networkfirewall_firewall.fw.arn
  logging_configuration {
    log_destination_config {
      log_type             = "ALERT"
      log_destination_type = "CloudWatchLogs"
      log_destination = {
        logGroup = aws_cloudwatch_log_group.fw_fw.name
      }
    }
  }
}

locals {
  fw_endpoint_id = one([for s in aws_networkfirewall_firewall.fw.firewall_status[0].sync_states : s.attachment[0].endpoint_id])
}
