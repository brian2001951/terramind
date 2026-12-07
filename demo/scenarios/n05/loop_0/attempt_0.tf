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


data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }
}

resource "aws_vpc" "sender" {
  cidr_block           = "10.51.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "sender-vpc" }
}

resource "aws_default_security_group" "sender" {
  vpc_id = aws_vpc.sender.id
}

resource "aws_subnet" "sender_private" {
  count             = 1
  vpc_id            = aws_vpc.sender.id
  cidr_block        = cidrsubnet(aws_vpc.sender.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "sender-private-${count.index}" }
}

resource "aws_route_table" "sender_private" {
  vpc_id = aws_vpc.sender.id
}

resource "aws_route_table_association" "sender_private" {
  count          = 1
  subnet_id      = aws_subnet.sender_private[count.index].id
  route_table_id = aws_route_table.sender_private.id
}

resource "aws_vpc" "recv" {
  cidr_block           = "10.52.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "recv-vpc" }
}

resource "aws_default_security_group" "recv" {
  vpc_id = aws_vpc.recv.id
}

resource "aws_subnet" "recv_private" {
  count             = 1
  vpc_id            = aws_vpc.recv.id
  cidr_block        = cidrsubnet(aws_vpc.recv.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "recv-private-${count.index}" }
}

resource "aws_route_table" "recv_private" {
  vpc_id = aws_vpc.recv.id
}

resource "aws_route_table_association" "recv_private" {
  count          = 1
  subnet_id      = aws_subnet.recv_private[count.index].id
  route_table_id = aws_route_table.recv_private.id
}

resource "aws_ec2_transit_gateway" "hub" {
  description                     = "hub transit gateway"
  amazon_side_asn                 = 64551
  auto_accept_shared_attachments  = "disable"
  default_route_table_association = "disable"
  default_route_table_propagation = "disable"
  dns_support                     = "enable"
  multicast_support               = "enable"
  tags                            = { Name = "hub-tgw" }
}

resource "aws_ec2_transit_gateway_vpc_attachment" "sender" {
  transit_gateway_id                              = aws_ec2_transit_gateway.hub.id
  vpc_id                                          = aws_vpc.sender.id
  subnet_ids                                      = aws_subnet.sender_private[*].id
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  tags                                            = { Name = "sender" }
}

resource "aws_ec2_transit_gateway_vpc_attachment" "recv" {
  transit_gateway_id                              = aws_ec2_transit_gateway.hub.id
  vpc_id                                          = aws_vpc.recv.id
  subnet_ids                                      = aws_subnet.recv_private[*].id
  transit_gateway_default_route_table_association = false
  transit_gateway_default_route_table_propagation = false
  tags                                            = { Name = "recv" }
}

resource "aws_ec2_transit_gateway_route_table" "hub" {
  transit_gateway_id = aws_ec2_transit_gateway.hub.id
  tags               = { Name = "hub" }
}

resource "aws_ec2_transit_gateway_route_table_association" "hub_sender" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.sender.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.hub.id
}

resource "aws_ec2_transit_gateway_route_table_association" "hub_recv" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.recv.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.hub.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "hub_sender" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.sender.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.hub.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "hub_recv" {
  transit_gateway_attachment_id  = aws_ec2_transit_gateway_vpc_attachment.recv.id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.hub.id
}

resource "aws_route" "sender_to_recv" {
  route_table_id         = aws_route_table.sender_private.id
  destination_cidr_block = "10.52.0.0/16"
  transit_gateway_id     = aws_ec2_transit_gateway.hub.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.sender]
}

resource "aws_route" "recv_to_sender" {
  route_table_id         = aws_route_table.recv_private.id
  destination_cidr_block = "10.51.0.0/16"
  transit_gateway_id     = aws_ec2_transit_gateway.hub.id
  depends_on             = [aws_ec2_transit_gateway_vpc_attachment.recv]
}

resource "aws_ec2_transit_gateway_multicast_domain" "market" {
  transit_gateway_id              = aws_ec2_transit_gateway.hub.id
  igmpv2_support                  = "disable"
  static_sources_support          = "enable"
  auto_accept_shared_associations = "disable"
  tags                            = { Name = "market-data" }
}

resource "aws_ec2_transit_gateway_multicast_domain_association" "sender" {
  transit_gateway_multicast_domain_id = aws_ec2_transit_gateway_multicast_domain.market.id
  transit_gateway_attachment_id       = aws_ec2_transit_gateway_vpc_attachment.sender.id
  subnet_id                           = aws_subnet.sender_private[0].id
}

resource "aws_ec2_transit_gateway_multicast_domain_association" "recv" {
  transit_gateway_multicast_domain_id = aws_ec2_transit_gateway_multicast_domain.market.id
  transit_gateway_attachment_id       = aws_ec2_transit_gateway_vpc_attachment.recv.id
  subnet_id                           = aws_subnet.recv_private[0].id
}

resource "aws_security_group" "mc_src" {
  name        = "mc-src-sg"
  description = "Multicast sender"
  vpc_id      = aws_vpc.sender.id
  egress {
    description     = "Multicast UDP to group"
    from_port       = 5000
    to_port         = 5000
    protocol        = "udp"
    cidr_blocks     = ["239.0.0.10/32"]
  }
}

resource "aws_security_group" "mc_rcv" {
  name        = "mc-rcv-sg"
  description = "Multicast receivers"
  vpc_id      = aws_vpc.recv.id
  ingress {
    description     = "Multicast UDP from sender VPC"
    from_port       = 5000
    to_port         = 5000
    protocol        = "udp"
    cidr_blocks     = ["10.51.0.0/16"]
  }
}

resource "aws_instance" "sender" {
  ami                    = data.aws_ami.al2023.id
  instance_type          = "c6i.large"
  subnet_id              = aws_subnet.sender_private[0].id
  vpc_security_group_ids = [aws_security_group.mc_src.id]
  ebs_optimized          = true
  source_dest_check      = false

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    encrypted = true
  }

  tags = { Name = "market-sender" }
}

resource "aws_instance" "receiver" {
  ami                    = data.aws_ami.al2023.id
  instance_type          = "c6i.large"
  subnet_id              = aws_subnet.recv_private[0].id
  vpc_security_group_ids = [aws_security_group.mc_rcv.id]
  ebs_optimized          = true

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    encrypted = true
  }

  tags = { Name = "market-receiver" }
}

resource "aws_ec2_transit_gateway_multicast_group_source" "sender" {
  transit_gateway_multicast_domain_id = aws_ec2_transit_gateway_multicast_domain_association.sender.transit_gateway_multicast_domain_id
  group_ip_address                    = "239.0.0.10"
  network_interface_id                = aws_instance.sender.primary_network_interface_id
}

resource "aws_ec2_transit_gateway_multicast_group_member" "receiver" {
  transit_gateway_multicast_domain_id = aws_ec2_transit_gateway_multicast_domain_association.recv.transit_gateway_multicast_domain_id
  group_ip_address                    = "239.0.0.10"
  network_interface_id                = aws_instance.receiver.primary_network_interface_id
}

resource "aws_customer_gateway" "onprem" {
  bgp_asn    = 65010
  ip_address = "203.0.113.5"
  type       = "ipsec.1"
  tags       = { Name = "onprem-cgw" }
}

resource "aws_vpn_connection" "onprem" {
  customer_gateway_id = aws_customer_gateway.onprem.id
  transit_gateway_id  = aws_ec2_transit_gateway.hub.id
  type                = "ipsec.1"
  static_routes_only  = false

  tunnel1_log_options {
    cloudwatch_log_options {
      log_enabled       = true
      log_group_arn     = aws_cloudwatch_log_group.onprem_vpn.arn
      log_output_format = "json"
    }
  }
  tunnel2_log_options {
    cloudwatch_log_options {
      log_enabled       = true
      log_group_arn     = aws_cloudwatch_log_group.onprem_vpn.arn
      log_output_format = "json"
    }
  }
}

resource "aws_cloudwatch_log_group" "onprem_vpn" {
  name              = "/vpn/onprem"
  retention_in_days = 365
}

resource "aws_ec2_transit_gateway_route_table_association" "hub_vpn" {
  transit_gateway_attachment_id  = aws_vpn_connection.onprem.transit_gateway_attachment_id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.hub.id
}

resource "aws_ec2_transit_gateway_route_table_propagation" "hub_vpn" {
  transit_gateway_attachment_id  = aws_vpn_connection.onprem.transit_gateway_attachment_id
  transit_gateway_route_table_id = aws_ec2_transit_gateway_route_table.hub.id
}
