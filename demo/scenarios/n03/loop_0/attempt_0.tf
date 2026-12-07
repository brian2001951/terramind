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


resource "aws_kms_key" "ai" {
  description             = "AI zone firewall encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }
}

resource "aws_vpc" "ai" {
  cidr_block           = "10.30.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "ai-vpc" }
}

resource "aws_default_security_group" "ai" {
  vpc_id = aws_vpc.ai.id
}

resource "aws_internet_gateway" "ai" {
  vpc_id = aws_vpc.ai.id
}

resource "aws_subnet" "ai_public" {
  vpc_id            = aws_vpc.ai.id
  cidr_block        = cidrsubnet(aws_vpc.ai.cidr_block, 8, 0)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "ai-public" }
}

resource "aws_subnet" "ai_firewall" {
  vpc_id            = aws_vpc.ai.id
  cidr_block        = cidrsubnet(aws_vpc.ai.cidr_block, 8, 1)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "ai-firewall" }
}

resource "aws_subnet" "ai_workload" {
  count             = 2
  vpc_id            = aws_vpc.ai.id
  cidr_block        = cidrsubnet(aws_vpc.ai.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "ai-workload-${count.index}" }
}

resource "aws_eip" "ai_nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "ai" {
  allocation_id = aws_eip.ai_nat.id
  subnet_id     = aws_subnet.ai_public.id
  depends_on    = [aws_internet_gateway.ai]
}

# public: 인터넷으로 나가고, 워크로드로 돌아오는 응답은 방화벽을 거친다
resource "aws_route_table" "ai_public" {
  vpc_id = aws_vpc.ai.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.ai.id
  }
}

resource "aws_route" "ai_public_return" {
  count                  = 2
  route_table_id         = aws_route_table.ai_public.id
  destination_cidr_block = aws_subnet.ai_workload[count.index].cidr_block
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "ai_public" {
  subnet_id      = aws_subnet.ai_public.id
  route_table_id = aws_route_table.ai_public.id
}

# firewall: 검사를 통과한 트래픽은 NAT로
resource "aws_route_table" "ai_firewall" {
  vpc_id = aws_vpc.ai.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.ai.id
  }
}

resource "aws_route_table_association" "ai_firewall" {
  subnet_id      = aws_subnet.ai_firewall.id
  route_table_id = aws_route_table.ai_firewall.id
}

# workload: 모든 외부 트래픽은 방화벽 엔드포인트로
resource "aws_route_table" "ai_workload" {
  vpc_id = aws_vpc.ai.id
}

resource "aws_route" "ai_workload_default" {
  route_table_id         = aws_route_table.ai_workload.id
  destination_cidr_block = "0.0.0.0/0"
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "ai_workload" {
  count          = 2
  subnet_id      = aws_subnet.ai_workload[count.index].id
  route_table_id = aws_route_table.ai_workload.id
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
        targets              = ["api.anthropic.com", "api.openai.com"]
      }
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.ai.arn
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
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.ai.arn
  }
}

resource "aws_networkfirewall_firewall" "fw" {
  name                = "fw-fw"
  firewall_policy_arn = aws_networkfirewall_firewall_policy.fw.arn
  vpc_id              = aws_vpc.ai.id
  delete_protection   = true

  subnet_mapping {
    subnet_id = aws_subnet.ai_firewall.id
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.ai.arn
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
  vpc_id      = aws_vpc.ai.id
  egress {
    description     = "HTTPS to AI gateway"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.ai.cidr_block]
  }
}

resource "aws_security_group" "gw" {
  name        = "gw-sg"
  description = "AI gateway"
  vpc_id      = aws_vpc.ai.id
  ingress {
    description     = "HTTPS from VPN users"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    security_groups = [aws_security_group.vpn.id]
  }
  egress {
    description     = "HTTPS to approved AI APIs via firewall"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = ["0.0.0.0/0"]
  }
}

resource "aws_instance" "ai_gateway" {
  ami                    = data.aws_ami.al2023.id
  instance_type          = "t3.small"
  subnet_id              = aws_subnet.ai_workload[0].id
  vpc_security_group_ids = [aws_security_group.gw.id]
  ebs_optimized          = true

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    encrypted   = true
    volume_type = "gp3"
  }

  tags = { Name = "ai-gateway" }
}

variable "vpn_server_certificate_arn" {
  description = "ACM certificate ARN for the Client VPN server"
  type        = string
}

variable "vpn_client_root_certificate_arn" {
  description = "ACM certificate ARN of the client root CA"
  type        = string
}

resource "aws_cloudwatch_log_group" "ai_vpn" {
  name              = "/client-vpn/ai"
  retention_in_days = 365
}

resource "aws_cloudwatch_log_stream" "ai_vpn" {
  name           = "connections"
  log_group_name = aws_cloudwatch_log_group.ai_vpn.name
}

resource "aws_ec2_client_vpn_endpoint" "ai" {
  description            = "ai client vpn"
  server_certificate_arn = var.vpn_server_certificate_arn
  client_cidr_block      = "172.30.0.0/22"
  vpc_id                 = aws_vpc.ai.id
  security_group_ids     = [aws_security_group.vpn.id]
  split_tunnel           = true
  session_timeout_hours  = 8

  authentication_options {
    type                       = "certificate-authentication"
    root_certificate_chain_arn = var.vpn_client_root_certificate_arn
  }

  connection_log_options {
    enabled               = true
    cloudwatch_log_group  = aws_cloudwatch_log_group.ai_vpn.name
    cloudwatch_log_stream = aws_cloudwatch_log_stream.ai_vpn.name
  }
}

resource "aws_ec2_client_vpn_network_association" "ai" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.ai.id
  subnet_id              = aws_subnet.ai_workload[0].id
}

resource "aws_ec2_client_vpn_authorization_rule" "ai" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.ai.id
  target_network_cidr    = aws_vpc.ai.cidr_block
  authorize_all_groups   = true
}

resource "aws_cloudwatch_log_group" "ai_flow" {
  name              = "/vpc/ai/flow-logs"
  retention_in_days = 365
}

data "aws_iam_policy_document" "ai_flow_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["vpc-flow-logs.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ai_flow" {
  name               = "ai-flow-logs"
  assume_role_policy = data.aws_iam_policy_document.ai_flow_assume.json
}

resource "aws_iam_role_policy" "ai_flow" {
  name = "write"
  role = aws_iam_role.ai_flow.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
      Resource = "${aws_cloudwatch_log_group.ai_flow.arn}:*"
    }]
  })
}

resource "aws_flow_log" "ai" {
  vpc_id          = aws_vpc.ai.id
  traffic_type    = "ALL"
  log_destination = aws_cloudwatch_log_group.ai_flow.arn
  iam_role_arn    = aws_iam_role.ai_flow.arn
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
