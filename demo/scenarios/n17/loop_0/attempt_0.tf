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


resource "aws_kms_key" "dev" {
  description             = "Dev linkage encryption"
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

resource "aws_ec2_transit_gateway" "dev" {
  description                     = "dev transit gateway"
  amazon_side_asn                 = 64617
  auto_accept_shared_attachments  = "disable"
  default_route_table_association = "disable"
  default_route_table_propagation = "disable"
  dns_support                     = "enable"
  tags                            = { Name = "dev-tgw" }
}

resource "aws_vpc" "inet" {
  cidr_block           = "10.170.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "inet-vpc" }
}

resource "aws_default_security_group" "inet" {
  vpc_id = aws_vpc.inet.id
}

resource "aws_internet_gateway" "inet" {
  vpc_id = aws_vpc.inet.id
}

resource "aws_subnet" "inet_public" {
  vpc_id            = aws_vpc.inet.id
  cidr_block        = cidrsubnet(aws_vpc.inet.cidr_block, 8, 0)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "inet-public" }
}

resource "aws_subnet" "inet_firewall" {
  vpc_id            = aws_vpc.inet.id
  cidr_block        = cidrsubnet(aws_vpc.inet.cidr_block, 8, 1)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "inet-firewall" }
}

resource "aws_subnet" "inet_workload" {
  count             = 2
  vpc_id            = aws_vpc.inet.id
  cidr_block        = cidrsubnet(aws_vpc.inet.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "inet-workload-${count.index}" }
}

resource "aws_eip" "inet_nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "inet" {
  allocation_id = aws_eip.inet_nat.id
  subnet_id     = aws_subnet.inet_public.id
  depends_on    = [aws_internet_gateway.inet]
}

# public: 인터넷으로 나가고, 워크로드로 돌아오는 응답은 방화벽을 거친다
resource "aws_route_table" "inet_public" {
  vpc_id = aws_vpc.inet.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.inet.id
  }
}

resource "aws_route" "inet_public_return" {
  count                  = 2
  route_table_id         = aws_route_table.inet_public.id
  destination_cidr_block = aws_subnet.inet_workload[count.index].cidr_block
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "inet_public" {
  subnet_id      = aws_subnet.inet_public.id
  route_table_id = aws_route_table.inet_public.id
}

# firewall: 검사를 통과한 트래픽은 NAT로
resource "aws_route_table" "inet_firewall" {
  vpc_id = aws_vpc.inet.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.inet.id
  }
}

resource "aws_route_table_association" "inet_firewall" {
  subnet_id      = aws_subnet.inet_firewall.id
  route_table_id = aws_route_table.inet_firewall.id
}

# workload: 모든 외부 트래픽은 방화벽 엔드포인트로
resource "aws_route_table" "inet_workload" {
  vpc_id = aws_vpc.inet.id
}

resource "aws_route" "inet_workload_default" {
  route_table_id         = aws_route_table.inet_workload.id
  destination_cidr_block = "0.0.0.0/0"
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "inet_workload" {
  count          = 2
  subnet_id      = aws_subnet.inet_workload[count.index].id
  route_table_id = aws_route_table.inet_workload.id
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
        targets              = ["github.com", "registry.npmjs.org", "pypi.org"]
      }
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.dev.arn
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
    key_id = aws_kms_key.dev.arn
  }
}

resource "aws_networkfirewall_firewall" "fw" {
  name                = "fw-fw"
  firewall_policy_arn = aws_networkfirewall_firewall_policy.fw.arn
  vpc_id              = aws_vpc.inet.id
  delete_protection   = true

  subnet_mapping {
    subnet_id = aws_subnet.inet_firewall.id
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.dev.arn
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

resource "aws_vpc" "rdev" {
  cidr_block           = "10.171.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "rdev-vpc" }
}

resource "aws_default_security_group" "rdev" {
  vpc_id = aws_vpc.rdev.id
}

resource "aws_subnet" "rdev_private" {
  count             = 2
  vpc_id            = aws_vpc.rdev.id
  cidr_block        = cidrsubnet(aws_vpc.rdev.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "rdev-private-${count.index}" }
}

resource "aws_route_table" "rdev_private" {
  vpc_id = aws_vpc.rdev.id
}

resource "aws_route_table_association" "rdev_private" {
  count          = 2
  subnet_id      = aws_subnet.rdev_private[count.index].id
  route_table_id = aws_route_table.rdev_private.id
}

resource "aws_ec2_transit_gateway_vpc_attachment" "inet" {
  transit_gateway_id                              = aws_ec2_transit_gateway.dev.id
  vpc_id                                          = aws_vpc.inet.id
  subnet_ids                                      = aws_subnet.inet_workload[*].id
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  appliance_mode_support                          = "enable"
  tags                                            = { Name = "inet" }
}

resource "aws_ec2_transit_gateway_vpc_attachment" "rdev" {
  transit_gateway_id                              = aws_ec2_transit_gateway.dev.id
  vpc_id                                          = aws_vpc.rdev.id
  subnet_ids                                      = aws_subnet.rdev_private[*].id
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  tags                                            = { Name = "rdev" }
}

resource "aws_ec2_transit_gateway_route_table" "rdev" {
  transit_gateway_id = aws_ec2_transit_gateway.dev.id
  tags               = { Name = "rdev" }
}

resource "aws_ec2_transit_gateway_route_table_association" "rdev_rdev" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.rdev.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.rdev.id
}

resource "aws_ec2_transit_gateway_route" "rdev_default" {
  destination_cidr_block         = "0.0.0.0/0"
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.inet.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.rdev.id
}

resource "aws_ec2_transit_gateway_route_table" "inet" {
  transit_gateway_id = aws_ec2_transit_gateway.dev.id
  tags               = { Name = "inet" }
}

resource "aws_ec2_transit_gateway_route_table_association" "inet_inet" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.inet.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.inet.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "inet_rdev" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.rdev.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.inet.id
}

resource "aws_route" "rdev_default" {
  route_table_id         = aws_route_table.rdev_private.id
  destination_cidr_block = "0.0.0.0/0"
  transit_gateway_id     = aws_ec2_transit_gateway.dev.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.rdev]
}

resource "aws_route" "fw_to_rdev" {
  route_table_id         = aws_route_table.inet_firewall.id
  destination_cidr_block = aws_vpc.rdev.cidr_block
  transit_gateway_id     = aws_ec2_transit_gateway.dev.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.inet]
}

resource "aws_route" "public_return_rdev" {
  route_table_id         = aws_route_table.inet_public.id
  destination_cidr_block = aws_vpc.rdev.cidr_block
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_security_group" "vpn" {
  name        = "vpn-sg"
  description = "Client VPN ENIs"
  vpc_id      = aws_vpc.rdev.id
  egress {
    description     = "SSH to dev servers"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.rdev.cidr_block]
  }
}

resource "aws_security_group" "devsrv" {
  name        = "devsrv-sg"
  description = "Dev server"
  vpc_id      = aws_vpc.rdev.id
  ingress {
    description     = "SSH from VPN users"
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.vpn.id]
  }
  egress {
    description     = "HTTPS to allowed registries"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = ["0.0.0.0/0"]
  }
}

resource "aws_instance" "dev_server" {
  ami                    = data.aws_ami.al2023.id
  instance_type          = "t3.large"
  subnet_id              = aws_subnet.rdev_private[0].id
  vpc_security_group_ids = [aws_security_group.devsrv.id]
  ebs_optimized          = true

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    encrypted   = true
    volume_type = "gp3"
  }

  tags = { Name = "dev-server" }
}

variable "vpn_server_certificate_arn" {
  description = "ACM certificate ARN for the Client VPN server"
  type        = string
}

variable "vpn_client_root_certificate_arn" {
  description = "ACM certificate ARN of the client root CA"
  type        = string
}

resource "aws_cloudwatch_log_group" "rdev_vpn" {
  name              = "/client-vpn/rdev"
  retention_in_days = 365
}

resource "aws_cloudwatch_log_stream" "rdev_vpn" {
  name           = "connections"
  log_group_name = aws_cloudwatch_log_group.rdev_vpn.name
}

resource "aws_ec2_client_vpn_endpoint" "rdev" {
  description            = "rdev client vpn"
  server_certificate_arn = var.vpn_server_certificate_arn
  client_cidr_block      = "172.17.0.0/22"
  vpc_id                 = aws_vpc.rdev.id
  security_group_ids     = [aws_security_group.vpn.id]
  split_tunnel           = true
  session_timeout_hours  = 8

  authentication_options {
    type                       = "certificate-authentication"
    root_certificate_chain_arn = var.vpn_client_root_certificate_arn
  }

  connection_log_options {
    enabled               = true
    cloudwatch_log_group  = aws_cloudwatch_log_group.rdev_vpn.name
    cloudwatch_log_stream = aws_cloudwatch_log_stream.rdev_vpn.name
  }
}

resource "aws_ec2_client_vpn_network_association" "rdev" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.rdev.id
  subnet_id              = aws_subnet.rdev_private[0].id
}

resource "aws_ec2_client_vpn_authorization_rule" "rdev" {
  client_vpn_endpoint_id = aws_ec2_client_vpn_endpoint.rdev.id
  target_network_cidr    = aws_vpc.rdev.cidr_block
  authorize_all_groups   = true
}
