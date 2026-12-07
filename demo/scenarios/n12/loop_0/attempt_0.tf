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


resource "aws_vpc" "wl1" {
  cidr_block           = "10.12.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "wl1-vpc" }
}

resource "aws_default_security_group" "wl1" {
  vpc_id = aws_vpc.wl1.id
}

resource "aws_subnet" "wl1_private" {
  count             = 2
  vpc_id            = aws_vpc.wl1.id
  cidr_block        = cidrsubnet(aws_vpc.wl1.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "wl1-private-${count.index}" }
}

resource "aws_route_table" "wl1_private" {
  vpc_id = aws_vpc.wl1.id
}

resource "aws_route_table_association" "wl1_private" {
  count          = 2
  subnet_id      = aws_subnet.wl1_private[count.index].id
  route_table_id = aws_route_table.wl1_private.id
}

resource "aws_vpc" "wl2" {
  cidr_block           = "10.13.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "wl2-vpc" }
}

resource "aws_default_security_group" "wl2" {
  vpc_id = aws_vpc.wl2.id
}

resource "aws_subnet" "wl2_private" {
  count             = 2
  vpc_id            = aws_vpc.wl2.id
  cidr_block        = cidrsubnet(aws_vpc.wl2.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "wl2-private-${count.index}" }
}

resource "aws_route_table" "wl2_private" {
  vpc_id = aws_vpc.wl2.id
}

resource "aws_route_table_association" "wl2_private" {
  count          = 2
  subnet_id      = aws_subnet.wl2_private[count.index].id
  route_table_id = aws_route_table.wl2_private.id
}

resource "aws_ec2_transit_gateway" "hub" {
  description                     = "hub transit gateway"
  amazon_side_asn                 = 64513
  auto_accept_shared_attachments  = "disable"
  default_route_table_association = "disable"
  default_route_table_propagation = "disable"
  dns_support                     = "enable"
  tags                            = { Name = "hub-tgw" }
}

resource "aws_ec2_transit_gateway_vpc_attachment" "wl1" {
  transit_gateway_id                              = aws_ec2_transit_gateway.hub.id
  vpc_id                                          = aws_vpc.wl1.id
  subnet_ids                                      = aws_subnet.wl1_private[*].id
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  tags                                            = { Name = "wl1" }
}

resource "aws_ec2_transit_gateway_vpc_attachment" "wl2" {
  transit_gateway_id                              = aws_ec2_transit_gateway.hub.id
  vpc_id                                          = aws_vpc.wl2.id
  subnet_ids                                      = aws_subnet.wl2_private[*].id
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  tags                                            = { Name = "wl2" }
}

resource "aws_ec2_transit_gateway_route_table" "hub" {
  transit_gateway_id = aws_ec2_transit_gateway.hub.id
  tags               = { Name = "hub" }
}

resource "aws_ec2_transit_gateway_route_table_association" "hub_wl1" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.wl1.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.hub.id
}

resource "aws_ec2_transit_gateway_route_table_association" "hub_wl2" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.wl2.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.hub.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "hub_wl1" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.wl1.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.hub.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "hub_wl2" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.wl2.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.hub.id
}

resource "aws_route" "wl1_onprem" {
  route_table_id         = aws_route_table.wl1_private.id
  destination_cidr_block = "192.168.0.0/16"
  transit_gateway_id     = aws_ec2_transit_gateway.hub.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.wl1]
}

resource "aws_route" "wl2_onprem" {
  route_table_id         = aws_route_table.wl2_private.id
  destination_cidr_block = "192.168.0.0/16"
  transit_gateway_id     = aws_ec2_transit_gateway.hub.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.wl2]
}

resource "aws_dx_gateway" "main" {
  name            = "hybrid-dxgw"
  amazon_side_asn = "64512"
}

resource "aws_dx_gateway_association" "tgw" {
  dx_gateway_id         = aws_dx_gateway.main.id
  associated_gateway_id = aws_ec2_transit_gateway.hub.id
  allowed_prefixes      = ["10.0.0.0/8"]
}

data "aws_ec2_transit_gateway_dx_gateway_attachment" "dx" {
  transit_gateway_id = aws_ec2_transit_gateway.hub.id
  dx_gateway_id      = aws_dx_gateway.main.id
  depends_on         = [aws_dx_gateway_association.tgw]
}

resource "aws_ec2_transit_gateway_route_table_association" "hub_dx" {
  transit_gateway_attachment_id  = data.aws_ec2_transit_gateway_dx_gateway_attachment.dx.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.hub.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "hub_dx" {
  transit_gateway_attachment_id  = data.aws_ec2_transit_gateway_dx_gateway_attachment.dx.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.hub.id
}

resource "aws_customer_gateway" "backup" {
  bgp_asn    = 65020
  ip_address = "198.51.100.20"
  type       = "ipsec.1"
  tags       = { Name = "backup-cgw" }
}

resource "aws_vpn_connection" "backup" {
  customer_gateway_id = aws_customer_gateway.backup.id
  transit_gateway_id  = aws_ec2_transit_gateway.hub.id
  type                = "ipsec.1"
  static_routes_only  = false

  tunnel1_log_options {
    cloudwatch_log_options {
      log_enabled       = true
      log_group_arn     = aws_cloudwatch_log_group.backup_vpn.arn
      log_output_format = "json"
    }
  }
  tunnel2_log_options {
    cloudwatch_log_options {
      log_enabled       = true
      log_group_arn     = aws_cloudwatch_log_group.backup_vpn.arn
      log_output_format = "json"
    }
  }
}

resource "aws_cloudwatch_log_group" "backup_vpn" {
  name              = "/vpn/backup"
  retention_in_days = 365
}

resource "aws_ec2_transit_gateway_route_table_association" "hub_vpn" {
  transit_gateway_attachment_id  = aws_vpn_connection.backup.transit_gateway_attachment_id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.hub.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "hub_vpn" {
  transit_gateway_attachment_id  = aws_vpn_connection.backup.transit_gateway_attachment_id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.hub.id
}
