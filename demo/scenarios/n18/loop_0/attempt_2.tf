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


resource "aws_kms_key" "cds" {
  description             = "Linkage zone firewall encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}


resource "aws_vpc" "link" {
  cidr_block           = "10.180.0.0/16"
  enable_dns_hostnames = true
  tags                 = { Name = "access-cds-linkage" }
}

resource "aws_default_security_group" "link" {
  vpc_id = aws_vpc.link.id
}

resource "aws_internet_gateway" "link" {
  vpc_id = aws_vpc.link.id
}

resource "aws_subnet" "fw" {
  vpc_id            = aws_vpc.link.id
  cidr_block        = "10.180.0.0/24"
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "firewall" }
}

resource "aws_subnet" "terminal" {
  vpc_id            = aws_vpc.link.id
  cidr_block        = "10.180.10.0/24"
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "terminal-subjects" }
}

resource "aws_subnet" "system" {
  vpc_id            = aws_vpc.link.id
  cidr_block        = "10.180.20.0/24"
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "system-subjects" }
}

# IGW로 들어오는 모든 트래픽은 단일 통제 지점(방화벽)을 거친다
resource "aws_route_table" "igw_edge" {
  vpc_id = aws_vpc.link.id
}

resource "aws_route" "edge_terminal" {
  route_table_id         = aws_route_table.igw_edge.id
  destination_cidr_block = aws_subnet.terminal.cidr_block
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route" "edge_system" {
  route_table_id         = aws_route_table.igw_edge.id
  destination_cidr_block = aws_subnet.system.cidr_block
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "igw_edge" {
  gateway_id     = aws_internet_gateway.link.id
  route_table_id = aws_route_table.igw_edge.id
}

resource "aws_route_table" "fw" {
  vpc_id = aws_vpc.link.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.link.id
  }
}

resource "aws_route_table_association" "fw" {
  subnet_id      = aws_subnet.fw.id
  route_table_id = aws_route_table.fw.id
}

resource "aws_route_table" "subjects" {
  vpc_id = aws_vpc.link.id
}

resource "aws_route" "subjects_default" {
  route_table_id         = aws_route_table.subjects.id
  destination_cidr_block = "0.0.0.0/0"
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "terminal" {
  subnet_id      = aws_subnet.terminal.id
  route_table_id = aws_route_table.subjects.id
}

resource "aws_route_table_association" "system" {
  subnet_id      = aws_subnet.system.id
  route_table_id = aws_route_table.subjects.id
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
        pass tcp any any -> 10.180.10.0/24 443 (msg:"terminal access over TLS"; flow:to_server; sid:1801; rev:1;)
        pass tcp 10.180.20.0/24 any -> any 443 (msg:"system outbound TLS"; flow:to_server; sid:1802; rev:1;)
      EOT
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.cds.arn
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
    key_id = aws_kms_key.cds.arn
  }
}

resource "aws_networkfirewall_firewall" "fw" {
  name                = "fw-fw"
  firewall_policy_arn = aws_networkfirewall_firewall_policy.fw.arn
  vpc_id              = aws_vpc.link.id
  delete_protection   = true

  subnet_mapping {
    subnet_id = aws_subnet.fw.id
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.cds.arn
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

resource "aws_network_acl" "terminal" {
  vpc_id     = aws_vpc.link.id
  subnet_ids = [aws_subnet.terminal.id]

  ingress {
    rule_no    = 100
    action     = "deny"
    protocol   = "-1"
    cidr_block = aws_subnet.system.cidr_block
    from_port  = 0
    to_port    = 0
  }
  ingress {
    rule_no    = 200
    action     = "allow"
    protocol   = "tcp"
    cidr_block = "0.0.0.0/0"
    from_port  = 443
    to_port    = 443
  }
  ingress {
    rule_no    = 300
    action     = "allow"
    protocol   = "tcp"
    cidr_block = "0.0.0.0/0"
    from_port  = 1024
    to_port    = 3388
  }
  ingress {
    rule_no    = 310
    action     = "allow"
    protocol   = "tcp"
    cidr_block = "0.0.0.0/0"
    from_port  = 3390
    to_port    = 65535
  }

  egress {
    rule_no    = 100
    action     = "deny"
    protocol   = "-1"
    cidr_block = aws_subnet.system.cidr_block
    from_port  = 0
    to_port    = 0
  }
  egress {
    rule_no    = 200
    action     = "allow"
    protocol   = "tcp"
    cidr_block = "0.0.0.0/0"
    from_port  = 443
    to_port    = 443
  }
  egress {
    rule_no    = 300
    action     = "allow"
    protocol   = "tcp"
    cidr_block = "0.0.0.0/0"
    from_port  = 1024
    to_port    = 65535
  }

  tags = { Name = "terminal" }
}

resource "aws_network_acl" "system" {
  vpc_id     = aws_vpc.link.id
  subnet_ids = [aws_subnet.system.id]

  ingress {
    rule_no    = 100
    action     = "deny"
    protocol   = "-1"
    cidr_block = aws_subnet.terminal.cidr_block
    from_port  = 0
    to_port    = 0
  }
  ingress {
    rule_no    = 200
    action     = "allow"
    protocol   = "tcp"
    cidr_block = "0.0.0.0/0"
    from_port  = 443
    to_port    = 443
  }
  ingress {
    rule_no    = 300
    action     = "allow"
    protocol   = "tcp"
    cidr_block = "0.0.0.0/0"
    from_port  = 1024
    to_port    = 3388
  }
  ingress {
    rule_no    = 310
    action     = "allow"
    protocol   = "tcp"
    cidr_block = "0.0.0.0/0"
    from_port  = 3390
    to_port    = 65535
  }

  egress {
    rule_no    = 100
    action     = "deny"
    protocol   = "-1"
    cidr_block = aws_subnet.terminal.cidr_block
    from_port  = 0
    to_port    = 0
  }
  egress {
    rule_no    = 200
    action     = "allow"
    protocol   = "tcp"
    cidr_block = "0.0.0.0/0"
    from_port  = 443
    to_port    = 443
  }
  egress {
    rule_no    = 300
    action     = "allow"
    protocol   = "tcp"
    cidr_block = "0.0.0.0/0"
    from_port  = 1024
    to_port    = 65535
  }

  tags = { Name = "system" }
}

resource "aws_security_group" "vpn" {
  name        = "vpn-sg"
  description = "Client VPN ENIs"
  vpc_id      = aws_vpc.link.id
  egress {
    description     = "HTTPS to terminal subnet"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_subnet.terminal.cidr_block]
  }
}

variable "vpn_server_certificate_arn" {
  description = "ACM certificate ARN for the Client VPN server"
  type        = string
}

variable "vpn_client_root_certificate_arn" {
  description = "ACM certificate ARN of the client root CA"
  type        = string
}

resource "aws_cloudwatch_log_group" "link_vpn" {
  name              = "/client-vpn/link"
  retention_in_days = 365
}

resource "aws_cloudwatch_log_stream" "link_vpn" {
  name           = "connections"
  log_group_name = aws_cloudwatch_log_group.link_vpn.name
}

resource "aws_ec2_client_vpn_endpoint" "link" {
  description            = "link client vpn"
  server_certificate_arn = var.vpn_server_certificate_arn
  client_cidr_block      = "172.18.0.0/22"
  vpc_id                 = aws_vpc.link.id
  security_group_ids     = [aws_security_group.vpn.id]
  split_tunnel           = true
  session_timeout_hours  = 8

  authentication_options {
    type                       = "certificate-authentication"
    root_certificate_chain_arn = var.vpn_client_root_certificate_arn
  }

  connection_log_options {
    enabled               = true
    cloudwatch_log_group  = aws_cloudwatch_log_group.link_vpn.name
    cloudwatch_log_stream = aws_cloudwatch_log_stream.link_vpn.name
  }
}

resource "aws_ec2_client_vpn_network_association" "link" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.link.id
  subnet_id              = aws_subnet.terminal.id
}

resource "aws_ec2_client_vpn_authorization_rule" "link" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.link.id
  target_network_cidr    = aws_subnet.terminal.cidr_block
  authorize_all_groups   = true
}
