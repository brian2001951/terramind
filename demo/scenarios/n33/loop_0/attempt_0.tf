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


resource "aws_kms_key" "zone" {
  description             = "Protection zone encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_vpc" "zone" {
  cidr_block           = "10.33.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "zone-vpc" }
}

resource "aws_default_security_group" "zone" {
  vpc_id = aws_vpc.zone.id
}

resource "aws_internet_gateway" "zone" {
  vpc_id = aws_vpc.zone.id
}

resource "aws_subnet" "zone_public" {
  vpc_id            = aws_vpc.zone.id
  cidr_block        = cidrsubnet(aws_vpc.zone.cidr_block, 8, 0)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "zone-public" }
}

resource "aws_subnet" "zone_firewall" {
  vpc_id            = aws_vpc.zone.id
  cidr_block        = cidrsubnet(aws_vpc.zone.cidr_block, 8, 1)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "zone-firewall" }
}

resource "aws_subnet" "zone_workload" {
  count             = 2
  vpc_id            = aws_vpc.zone.id
  cidr_block        = cidrsubnet(aws_vpc.zone.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "zone-workload-${count.index}" }
}

resource "aws_eip" "zone_nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "zone" {
  allocation_id = aws_eip.zone_nat.id
  subnet_id     = aws_subnet.zone_public.id
  depends_on    = [aws_internet_gateway.zone]
}

# public: 인터넷으로 나가고, 워크로드로 돌아오는 응답은 방화벽을 거친다
resource "aws_route_table" "zone_public" {
  vpc_id = aws_vpc.zone.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.zone.id
  }
}

resource "aws_route" "zone_public_return" {
  count                  = 2
  route_table_id         = aws_route_table.zone_public.id
  destination_cidr_block = aws_subnet.zone_workload[count.index].cidr_block
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "zone_public" {
  subnet_id      = aws_subnet.zone_public.id
  route_table_id = aws_route_table.zone_public.id
}

# firewall: 검사를 통과한 트래픽은 NAT로
resource "aws_route_table" "zone_firewall" {
  vpc_id = aws_vpc.zone.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.zone.id
  }
}

resource "aws_route_table_association" "zone_firewall" {
  subnet_id      = aws_subnet.zone_firewall.id
  route_table_id = aws_route_table.zone_firewall.id
}

# workload: 모든 외부 트래픽은 방화벽 엔드포인트로
resource "aws_route_table" "zone_workload" {
  vpc_id = aws_vpc.zone.id
}

resource "aws_route" "zone_workload_default" {
  route_table_id         = aws_route_table.zone_workload.id
  destination_cidr_block = "0.0.0.0/0"
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "zone_workload" {
  count          = 2
  subnet_id      = aws_subnet.zone_workload[count.index].id
  route_table_id = aws_route_table.zone_workload.id
}

resource "aws_networkfirewall_rule_group" "fw_domains" {
  name     = "fw-domain-allow"
  type     = "STATEFUL"
  capacity = 100

  rule_group {
    stateful_rule_options {
      rule_order = "STRICT_ORDER"
    }
    rules_source {
      rules_source_list {
        generated_rules_type = "ALLOWLIST"
        target_types         = ["TLS_SNI", "HTTP_HOST"]
        targets              = [".slack.com", ".office.com", ".zoom.us"]
      }
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.zone.arn
  }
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
        drop tcp any any -> any 445 (msg:"block SMB egress"; sid:3301; rev:1;)
        drop tls any any -> any any (msg:"block TLS 1.0/1.1"; ssl_version:tls1.0,tls1.1; sid:3302; rev:1;)
      EOT
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.zone.arn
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
      resource_arn = aws_networkfirewall_rule_group.fw_domains.arn
    }
    stateful_rule_group_reference {
      priority     = 2
      resource_arn = aws_networkfirewall_rule_group.fw_ips.arn
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.zone.arn
  }
}

resource "aws_networkfirewall_firewall" "fw" {
  name                = "fw-fw"
  firewall_policy_arn = aws_networkfirewall_firewall_policy.fw.arn
  vpc_id              = aws_vpc.zone.id
  delete_protection   = true

  subnet_mapping {
    subnet_id = aws_subnet.zone_firewall.id
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.zone.arn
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

resource "aws_security_group" "vpn" {
  name        = "vpn-sg"
  description = "Client VPN ENIs"
  vpc_id      = aws_vpc.zone.id
  egress {
    description     = "HTTPS to approved services"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = ["0.0.0.0/0"]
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

resource "aws_cloudwatch_log_group" "zone_vpn" {
  name              = "/client-vpn/zone"
  retention_in_days = 365
}

resource "aws_cloudwatch_log_stream" "zone_vpn" {
  name           = "connections"
  log_group_name = aws_cloudwatch_log_group.zone_vpn.name
}

resource "aws_ec2_client_vpn_endpoint" "zone" {
  description            = "zone client vpn"
  server_certificate_arn = var.vpn_server_certificate_arn
  client_cidr_block      = "172.33.0.0/22"
  vpc_id                 = aws_vpc.zone.id
  security_group_ids     = [aws_security_group.vpn.id]
  split_tunnel           = false
  session_timeout_hours  = 8

  authentication_options {
    type                       = "certificate-authentication"
    root_certificate_chain_arn = var.vpn_client_root_certificate_arn
  }

  connection_log_options {
    enabled               = true
    cloudwatch_log_group  = aws_cloudwatch_log_group.zone_vpn.name
    cloudwatch_log_stream = aws_cloudwatch_log_stream.zone_vpn.name
  }
}

resource "aws_ec2_client_vpn_network_association" "zone" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.zone.id
  subnet_id              = aws_subnet.zone_workload[0].id
}

resource "aws_ec2_client_vpn_authorization_rule" "zone" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.zone.id
  target_network_cidr    = "0.0.0.0/0"
  authorize_all_groups   = true
}

resource "aws_ec2_client_vpn_route" "internet" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.zone.id
  destination_cidr_block = "0.0.0.0/0"
  target_vpc_subnet_id   = aws_ec2_client_vpn_network_association.zone.subnet_id
}

resource "aws_cloudwatch_log_group" "zone_flow" {
  name              = "/vpc/zone/flow-logs"
  retention_in_days = 365
}

data "aws_iam_policy_document" "zone_flow_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["vpc-flow-logs.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "zone_flow" {
  name               = "zone-flow-logs"
  assume_role_policy = data.aws_iam_policy_document.zone_flow_assume.json
}

resource "aws_iam_role_policy" "zone_flow" {
  name = "write"
  role = aws_iam_role.zone_flow.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
      Resource = "${aws_cloudwatch_log_group.zone_flow.arn}:*"
    }]
  })
}

resource "aws_flow_log" "zone" {
  vpc_id          = aws_vpc.zone.id
  traffic_type    = "ALL"
  log_destination = aws_cloudwatch_log_group.zone_flow.arn
  iam_role_arn    = aws_iam_role.zone_flow.arn
}

resource "aws_guardduty_detector" "main" {
  enable                       = true
  finding_publishing_frequency = "FIFTEEN_MINUTES"
}

# 조직의 GuardDuty 위임 관리자 계정에서 적용 (구성원 계정 자동 활성화)
resource "aws_guardduty_organization_configuration" "main" {
  detector_id                      = aws_guardduty_detector.main.id
  auto_enable_organization_members = "ALL"
}
