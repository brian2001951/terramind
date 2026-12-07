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
  description             = "Inspection firewall encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_ec2_transit_gateway" "cds" {
  description                     = "cds transit gateway"
  amazon_side_asn                 = 64540
  auto_accept_shared_attachments  = "disable"
  default_route_table_association = "disable"
  default_route_table_propagation = "disable"
  dns_support                     = "enable"
  tags                            = { Name = "cds-tgw" }
}

resource "aws_vpc" "sens" {
  cidr_block           = "10.41.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "sens-vpc" }
}

resource "aws_default_security_group" "sens" {
  vpc_id = aws_vpc.sens.id
}

resource "aws_subnet" "sens_private" {
  count             = 2
  vpc_id            = aws_vpc.sens.id
  cidr_block        = cidrsubnet(aws_vpc.sens.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "sens-private-${count.index}" }
}

resource "aws_route_table" "sens_private" {
  vpc_id = aws_vpc.sens.id
}

resource "aws_route_table_association" "sens_private" {
  count          = 2
  subnet_id      = aws_subnet.sens_private[count.index].id
  route_table_id = aws_route_table.sens_private.id
}

resource "aws_vpc" "open" {
  cidr_block           = "10.42.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "open-vpc" }
}

resource "aws_default_security_group" "open" {
  vpc_id = aws_vpc.open.id
}

resource "aws_subnet" "open_private" {
  count             = 2
  vpc_id            = aws_vpc.open.id
  cidr_block        = cidrsubnet(aws_vpc.open.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "open-private-${count.index}" }
}

resource "aws_route_table" "open_private" {
  vpc_id = aws_vpc.open.id
}

resource "aws_route_table_association" "open_private" {
  count          = 2
  subnet_id      = aws_subnet.open_private[count.index].id
  route_table_id = aws_route_table.open_private.id
}

resource "aws_vpc" "insp" {
  cidr_block = "10.40.0.0/16"
  tags       = { Name = "insp-vpc" }
}

resource "aws_default_security_group" "insp" {
  vpc_id = aws_vpc.insp.id
}

resource "aws_subnet" "insp_tgw" {
  vpc_id            = aws_vpc.insp.id
  cidr_block        = cidrsubnet(aws_vpc.insp.cidr_block, 8, 0)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "insp-tgw-attach" }
}

resource "aws_subnet" "insp_fw" {
  vpc_id            = aws_vpc.insp.id
  cidr_block        = cidrsubnet(aws_vpc.insp.cidr_block, 8, 1)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "insp-firewall" }
}

resource "aws_route_table" "insp_tgw" {
  vpc_id = aws_vpc.insp.id
}

resource "aws_route" "insp_tgw_to_fw" {
  route_table_id         = aws_route_table.insp_tgw.id
  destination_cidr_block = "0.0.0.0/0"
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "insp_tgw" {
  subnet_id      = aws_subnet.insp_tgw.id
  route_table_id = aws_route_table.insp_tgw.id
}

resource "aws_route_table" "insp_fw" {
  vpc_id = aws_vpc.insp.id
}

resource "aws_route" "insp_fw_to_tgw" {
  route_table_id         = aws_route_table.insp_fw.id
  destination_cidr_block = "10.0.0.0/8"
  transit_gateway_id     = aws_ec2_transit_gateway.cds.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.insp]
}

resource "aws_route_table_association" "insp_fw" {
  subnet_id      = aws_subnet.insp_fw.id
  route_table_id = aws_route_table.insp_fw.id
}

resource "aws_ec2_transit_gateway_vpc_attachment" "insp" {
  transit_gateway_id                              = aws_ec2_transit_gateway.cds.id
  vpc_id                                          = aws_vpc.insp.id
  subnet_ids                                      = [aws_subnet.insp_tgw.id]
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  appliance_mode_support                          = "enable"
  tags                                            = { Name = "insp" }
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
        pass tcp 10.41.0.0/16 any -> 10.42.0.0/16 443 (msg:"S to O over approved TLS"; flow:to_server; sid:4101; rev:1;)
        pass tcp 10.42.0.0/16 any -> 10.41.0.0/16 443 (msg:"O to S over approved TLS"; flow:to_server; sid:4102; rev:1;)
        alert ip any any -> any any (msg:"cross-domain flow"; sid:4199; rev:1;)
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
  vpc_id              = aws_vpc.insp.id
  delete_protection   = true

  subnet_mapping {
    subnet_id = aws_subnet.insp_fw.id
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

resource "aws_ec2_transit_gateway_vpc_attachment" "sens" {
  transit_gateway_id                              = aws_ec2_transit_gateway.cds.id
  vpc_id                                          = aws_vpc.sens.id
  subnet_ids                                      = aws_subnet.sens_private[*].id
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  tags                                            = { Name = "sens" }
}

resource "aws_ec2_transit_gateway_vpc_attachment" "open" {
  transit_gateway_id                              = aws_ec2_transit_gateway.cds.id
  vpc_id                                          = aws_vpc.open.id
  subnet_ids                                      = aws_subnet.open_private[*].id
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  tags                                            = { Name = "open" }
}

resource "aws_ec2_transit_gateway_route_table" "spoke" {
  transit_gateway_id = aws_ec2_transit_gateway.cds.id
  tags               = { Name = "spoke" }
}

resource "aws_ec2_transit_gateway_route_table_association" "spoke_sens" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.sens.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.spoke.id
}

resource "aws_ec2_transit_gateway_route_table_association" "spoke_open" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.open.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.spoke.id
}

resource "aws_ec2_transit_gateway_route" "spoke_default" {
  destination_cidr_block         = "0.0.0.0/0"
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.insp.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.spoke.id
}

resource "aws_ec2_transit_gateway_route_table" "insp" {
  transit_gateway_id = aws_ec2_transit_gateway.cds.id
  tags               = { Name = "insp" }
}

resource "aws_ec2_transit_gateway_route_table_association" "insp_insp" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.insp.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.insp.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "insp_sens" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.sens.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.insp.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "insp_open" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.open.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.insp.id
}

resource "aws_route" "sens_default" {
  route_table_id         = aws_route_table.sens_private.id
  destination_cidr_block = "0.0.0.0/0"
  transit_gateway_id     = aws_ec2_transit_gateway.cds.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.sens]
}

resource "aws_route" "open_default" {
  route_table_id         = aws_route_table.open_private.id
  destination_cidr_block = "0.0.0.0/0"
  transit_gateway_id     = aws_ec2_transit_gateway.cds.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.open]
}
