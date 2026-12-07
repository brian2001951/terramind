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


resource "aws_kms_key" "wl" {
  description             = "Wireless zone firewall encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_vpc" "wl" {
  cidr_block           = "10.110.0.0/16"
  enable_dns_hostnames = true
  tags                 = { Name = "wireless-zone" }
}

resource "aws_default_security_group" "wl" {
  vpc_id = aws_vpc.wl.id
}

resource "aws_subnet" "vpn" {
  vpc_id            = aws_vpc.wl.id
  cidr_block        = "10.110.0.0/24"
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "vpn-association" }
}

resource "aws_subnet" "fw" {
  vpc_id            = aws_vpc.wl.id
  cidr_block        = "10.110.1.0/24"
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "firewall" }
}

resource "aws_subnet" "s" {
  vpc_id            = aws_vpc.wl.id
  cidr_block        = "10.110.10.0/24"
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "sensitive-S" }
}

resource "aws_subnet" "o" {
  vpc_id            = aws_vpc.wl.id
  cidr_block        = "10.110.20.0/24"
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "open-O" }
}

# VPN에서 S/O로 가는 트래픽은 VPC 내부 경로보다 구체적인 경로로 방화벽을 거친다
resource "aws_route_table" "vpn" {
  vpc_id = aws_vpc.wl.id
}

resource "aws_route" "vpn_to_s" {
  route_table_id         = aws_route_table.vpn.id
  destination_cidr_block = aws_subnet.s.cidr_block
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route" "vpn_to_o" {
  route_table_id         = aws_route_table.vpn.id
  destination_cidr_block = aws_subnet.o.cidr_block
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "vpn" {
  subnet_id      = aws_subnet.vpn.id
  route_table_id = aws_route_table.vpn.id
}

resource "aws_route_table" "zones" {
  vpc_id = aws_vpc.wl.id
}

resource "aws_route" "zones_to_vpn" {
  route_table_id         = aws_route_table.zones.id
  destination_cidr_block = aws_subnet.vpn.cidr_block
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "s" {
  subnet_id      = aws_subnet.s.id
  route_table_id = aws_route_table.zones.id
}

resource "aws_route_table_association" "o" {
  subnet_id      = aws_subnet.o.id
  route_table_id = aws_route_table.zones.id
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
        pass tcp 10.110.0.0/24 any -> 10.110.10.0/24 443 (msg:"VPN to S over TLS"; flow:to_server; sid:1101; rev:1;)
        pass tcp 10.110.0.0/24 any -> 10.110.20.0/24 443 (msg:"VPN to O over TLS"; flow:to_server; sid:1102; rev:1;)
        drop tcp any any -> any [22,23,445,3389] (msg:"block admin and SMB from wireless"; sid:1103; rev:1;)
      EOT
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.wl.arn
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
    key_id = aws_kms_key.wl.arn
  }
}

resource "aws_networkfirewall_firewall" "fw" {
  name                = "fw-fw"
  firewall_policy_arn = aws_networkfirewall_firewall_policy.fw.arn
  vpc_id              = aws_vpc.wl.id
  delete_protection   = true

  subnet_mapping {
    subnet_id = aws_subnet.fw.id
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.wl.arn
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

resource "aws_network_acl" "s_zone" {
  vpc_id     = aws_vpc.wl.id
  subnet_ids = [aws_subnet.s.id]

  ingress {
    rule_no    = 100
    action     = "deny"
    protocol   = "-1"
    cidr_block = aws_subnet.o.cidr_block
    from_port  = 0
    to_port    = 0
  }
  ingress {
    rule_no    = 200
    action     = "allow"
    protocol   = "tcp"
    cidr_block = aws_subnet.vpn.cidr_block
    from_port  = 443
    to_port    = 443
  }
  ingress {
    rule_no    = 300
    action     = "allow"
    protocol   = "tcp"
    cidr_block = aws_subnet.vpn.cidr_block
    from_port  = 1024
    to_port    = 65535
  }

  egress {
    rule_no    = 100
    action     = "deny"
    protocol   = "-1"
    cidr_block = aws_subnet.o.cidr_block
    from_port  = 0
    to_port    = 0
  }
  egress {
    rule_no    = 200
    action     = "allow"
    protocol   = "tcp"
    cidr_block = aws_subnet.vpn.cidr_block
    from_port  = 443
    to_port    = 443
  }
  egress {
    rule_no    = 300
    action     = "allow"
    protocol   = "tcp"
    cidr_block = aws_subnet.vpn.cidr_block
    from_port  = 1024
    to_port    = 65535
  }

  tags = { Name = "s_zone" }
}

resource "aws_network_acl" "o_zone" {
  vpc_id     = aws_vpc.wl.id
  subnet_ids = [aws_subnet.o.id]

  ingress {
    rule_no    = 100
    action     = "deny"
    protocol   = "-1"
    cidr_block = aws_subnet.s.cidr_block
    from_port  = 0
    to_port    = 0
  }
  ingress {
    rule_no    = 200
    action     = "allow"
    protocol   = "tcp"
    cidr_block = aws_subnet.vpn.cidr_block
    from_port  = 443
    to_port    = 443
  }
  ingress {
    rule_no    = 300
    action     = "allow"
    protocol   = "tcp"
    cidr_block = aws_subnet.vpn.cidr_block
    from_port  = 1024
    to_port    = 65535
  }

  egress {
    rule_no    = 100
    action     = "deny"
    protocol   = "-1"
    cidr_block = aws_subnet.s.cidr_block
    from_port  = 0
    to_port    = 0
  }
  egress {
    rule_no    = 200
    action     = "allow"
    protocol   = "tcp"
    cidr_block = aws_subnet.vpn.cidr_block
    from_port  = 443
    to_port    = 443
  }
  egress {
    rule_no    = 300
    action     = "allow"
    protocol   = "tcp"
    cidr_block = aws_subnet.vpn.cidr_block
    from_port  = 1024
    to_port    = 65535
  }

  tags = { Name = "o_zone" }
}

resource "aws_security_group" "vpn" {
  name        = "vpn-sg"
  description = "Client VPN ENIs"
  vpc_id      = aws_vpc.wl.id
  egress {
    description     = "HTTPS to S and O zones"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_subnet.s.cidr_block, aws_subnet.o.cidr_block]
  }
}

variable "vpn_server_certificate_arn" {
  description = "ACM certificate ARN for the Client VPN server"
  type        = string
}

variable "saml_provider_arn" {
  description = "IAM SAML provider ARN of the organization IdP"
  type        = string
}

resource "aws_cloudwatch_log_group" "wl_vpn" {
  name              = "/client-vpn/wl"
  retention_in_days = 365
}

resource "aws_cloudwatch_log_stream" "wl_vpn" {
  name           = "connections"
  log_group_name = aws_cloudwatch_log_group.wl_vpn.name
}

resource "aws_ec2_client_vpn_endpoint" "wl" {
  description            = "wl client vpn"
  server_certificate_arn = var.vpn_server_certificate_arn
  client_cidr_block      = "172.11.0.0/22"
  vpc_id                 = aws_vpc.wl.id
  security_group_ids     = [aws_security_group.vpn.id]
  split_tunnel           = true
  session_timeout_hours  = 8

  authentication_options {
    type              = "federated-authentication"
    saml_provider_arn = var.saml_provider_arn
  }

  connection_log_options {
    enabled               = true
    cloudwatch_log_group  = aws_cloudwatch_log_group.wl_vpn.name
    cloudwatch_log_stream = aws_cloudwatch_log_stream.wl_vpn.name
  }
}

resource "aws_ec2_client_vpn_network_association" "wl" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.wl.id
  subnet_id              = aws_subnet.vpn.id
}

variable "s_group_id" {
  description = "IdP group ID allowed to reach the s subnet"
  type        = string
}

resource "aws_ec2_client_vpn_authorization_rule" "wl_s" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.wl.id
  target_network_cidr    = aws_subnet.s.cidr_block
  access_group_id        = var.s_group_id
}

variable "o_group_id" {
  description = "IdP group ID allowed to reach the o subnet"
  type        = string
}

resource "aws_ec2_client_vpn_authorization_rule" "wl_o" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.wl.id
  target_network_cidr    = aws_subnet.o.cidr_block
  access_group_id        = var.o_group_id
}
