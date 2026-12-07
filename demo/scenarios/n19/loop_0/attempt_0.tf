terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "aws" {
  region = "ap-northeast-2"
}


resource "aws_kms_key" "vdi" {
  description             = "WorkSpaces and firewall encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_vpc" "vdi" {
  cidr_block           = "10.190.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "vdi-vpc" }
}

resource "aws_default_security_group" "vdi" {
  vpc_id = aws_vpc.vdi.id
}

resource "aws_internet_gateway" "vdi" {
  vpc_id = aws_vpc.vdi.id
}

resource "aws_subnet" "vdi_public" {
  vpc_id            = aws_vpc.vdi.id
  cidr_block        = cidrsubnet(aws_vpc.vdi.cidr_block, 8, 0)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "vdi-public" }
}

resource "aws_subnet" "vdi_firewall" {
  vpc_id            = aws_vpc.vdi.id
  cidr_block        = cidrsubnet(aws_vpc.vdi.cidr_block, 8, 1)
  availability_zone = "ap-northeast-2a"
  tags              = { Name = "vdi-firewall" }
}

resource "aws_subnet" "vdi_workload" {
  count             = 2
  vpc_id            = aws_vpc.vdi.id
  cidr_block        = cidrsubnet(aws_vpc.vdi.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "vdi-workload-${count.index}" }
}

resource "aws_eip" "vdi_nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "vdi" {
  allocation_id = aws_eip.vdi_nat.id
  subnet_id     = aws_subnet.vdi_public.id
  depends_on    = [aws_internet_gateway.vdi]
}

# public: 인터넷으로 나가고, 워크로드로 돌아오는 응답은 방화벽을 거친다
resource "aws_route_table" "vdi_public" {
  vpc_id = aws_vpc.vdi.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.vdi.id
  }
}

resource "aws_route" "vdi_public_return" {
  count                  = 2
  route_table_id         = aws_route_table.vdi_public.id
  destination_cidr_block = aws_subnet.vdi_workload[count.index].cidr_block
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "vdi_public" {
  subnet_id      = aws_subnet.vdi_public.id
  route_table_id = aws_route_table.vdi_public.id
}

# firewall: 검사를 통과한 트래픽은 NAT로
resource "aws_route_table" "vdi_firewall" {
  vpc_id = aws_vpc.vdi.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.vdi.id
  }
}

resource "aws_route_table_association" "vdi_firewall" {
  subnet_id      = aws_subnet.vdi_firewall.id
  route_table_id = aws_route_table.vdi_firewall.id
}

# workload: 모든 외부 트래픽은 방화벽 엔드포인트로
resource "aws_route_table" "vdi_workload" {
  vpc_id = aws_vpc.vdi.id
}

resource "aws_route" "vdi_workload_default" {
  route_table_id         = aws_route_table.vdi_workload.id
  destination_cidr_block = "0.0.0.0/0"
  vpc_endpoint_id        = local.fw_endpoint_id
}

resource "aws_route_table_association" "vdi_workload" {
  count          = 2
  subnet_id      = aws_subnet.vdi_workload[count.index].id
  route_table_id = aws_route_table.vdi_workload.id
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
        targets              = ["slack.com", ".slack.com", ".office.com"]
      }
    }
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.vdi.arn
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
    key_id = aws_kms_key.vdi.arn
  }
}

resource "aws_networkfirewall_firewall" "fw" {
  name                = "fw-fw"
  firewall_policy_arn = aws_networkfirewall_firewall_policy.fw.arn
  vpc_id              = aws_vpc.vdi.id
  delete_protection   = true

  subnet_mapping {
    subnet_id = aws_subnet.vdi_firewall.id
  }

  encryption_configuration {
    type   = "CUSTOMER_KMS"
    key_id = aws_kms_key.vdi.arn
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

variable "workspace_users" {
  description = "AD user names that receive a WorkSpace"
  type        = list(string)
  default     = ["kim", "lee"]
}

resource "random_password" "vdi_ad" {
  length           = 24
  special          = true
  override_special = "!#%*-_"
}

resource "aws_directory_service_directory" "vdi" {
  name     = "corp.vdi.internal"
  password = random_password.vdi_ad.result
  edition  = "Standard"
  type     = "MicrosoftAD"

  vpc_settings {
    vpc_id     = aws_vpc.vdi.id
    subnet_ids = aws_subnet.vdi_workload[*].id
  }
}

resource "aws_workspaces_directory" "vdi" {
  directory_id = aws_directory_service_directory.vdi.id
  subnet_ids   = aws_subnet.vdi_workload[*].id

  self_service_permissions {
    change_compute_type  = false
    increase_volume_size = false
    rebuild_workspace    = false
    restart_workspace    = true
    switch_running_mode  = false
  }

  workspace_access_properties {
    device_type_osx        = "ALLOW"
    device_type_windows    = "ALLOW"
    device_type_web        = "DENY"
    device_type_ios        = "DENY"
    device_type_android    = "DENY"
    device_type_linux      = "DENY"
    device_type_chromeos   = "DENY"
    device_type_zeroclient = "DENY"
  }

  workspace_creation_properties {
    enable_internet_access              = false
    enable_maintenance_mode             = true
    user_enabled_as_local_administrator = false
  }
}

data "aws_workspaces_bundle" "vdi" {
  owner = "AMAZON"
  name  = "Standard with Windows 10 (Server 2022 based) (WSP)"
}

resource "aws_workspaces_workspace" "vdi" {
  for_each     = toset(var.workspace_users)
  directory_id = aws_workspaces_directory.vdi.id
  bundle_id    = data.aws_workspaces_bundle.vdi.id
  user_name    = each.value

  root_volume_encryption_enabled = true
  user_volume_encryption_enabled = true
  volume_encryption_key          = aws_kms_key.vdi.arn

  workspace_properties {
    running_mode                              = "AUTO_STOP"
    running_mode_auto_stop_timeout_in_minutes = 60
  }
}
