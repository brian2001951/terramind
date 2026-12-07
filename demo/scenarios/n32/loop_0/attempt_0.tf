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

data "aws_caller_identity" "current" {}

resource "aws_kms_key" "hpc" {
  description             = "EFS encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_vpc" "hpc" {
  cidr_block           = "10.32.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "hpc-vpc" }
}

resource "aws_default_security_group" "hpc" {
  vpc_id = aws_vpc.hpc.id
}

resource "aws_internet_gateway" "hpc" {
  vpc_id = aws_vpc.hpc.id
}

resource "aws_subnet" "hpc_public" {
  count             = 2
  vpc_id            = aws_vpc.hpc.id
  cidr_block        = cidrsubnet(aws_vpc.hpc.cidr_block, 8, count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "hpc-public-${count.index}" }
}

resource "aws_route_table" "hpc_public" {
  vpc_id = aws_vpc.hpc.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.hpc.id
  }
}

resource "aws_route_table_association" "hpc_public" {
  count          = 2
  subnet_id      = aws_subnet.hpc_public[count.index].id
  route_table_id = aws_route_table.hpc_public.id
}

resource "aws_eip" "hpc_nat" {
  domain = "vpc"
}

resource "aws_nat_gateway" "hpc" {
  allocation_id = aws_eip.hpc_nat.id
  subnet_id     = aws_subnet.hpc_public[0].id
  depends_on    = [aws_internet_gateway.hpc]
}

resource "aws_subnet" "hpc_private" {
  count             = 2
  vpc_id            = aws_vpc.hpc.id
  cidr_block        = cidrsubnet(aws_vpc.hpc.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "hpc-private-${count.index}" }
}

resource "aws_route_table" "hpc_private" {
  vpc_id = aws_vpc.hpc.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.hpc.id
  }
}

resource "aws_route_table_association" "hpc_private" {
  count          = 2
  subnet_id      = aws_subnet.hpc_private[count.index].id
  route_table_id = aws_route_table.hpc_private.id
}

resource "aws_security_group" "compute" {
  name        = "compute-sg"
  description = "Batch GPU compute nodes"
  vpc_id      = aws_vpc.hpc.id
  egress {
    description     = "NFS to EFS"
    from_port       = 2049
    to_port         = 2049
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.hpc.cidr_block]
  }
  egress {
    description     = "HTTPS for images and APIs"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = ["0.0.0.0/0"]
  }
}

resource "aws_security_group" "efs" {
  name        = "efs-sg"
  description = "EFS mount targets"
  vpc_id      = aws_vpc.hpc.id
  ingress {
    description     = "NFS from compute"
    from_port       = 2049
    to_port         = 2049
    protocol        = "tcp"
    security_groups = [aws_security_group.compute.id]
  }
}

data "aws_iam_policy_document" "batch_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["batch.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "inst_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "job_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_efs_file_system" "datasets" {
  creation_token = "hpc-datasets"
  encrypted      = true
  kms_key_id     = aws_kms_key.hpc.arn
}

resource "aws_efs_mount_target" "datasets" {
  count           = 2
  file_system_id  = aws_efs_file_system.datasets.id
  subnet_id       = aws_subnet.hpc_private[count.index].id
  security_groups = [aws_security_group.efs.id]
}

resource "aws_efs_access_point" "datasets" {
  file_system_id = aws_efs_file_system.datasets.id

  posix_user {
    uid = 1000
    gid = 1000
  }

  root_directory {
    path = "/datasets"
    creation_info {
      owner_uid   = 1000
      owner_gid   = 1000
      permissions = "750"
    }
  }
}

resource "aws_placement_group" "gpu" {
  name     = "hpc-gpu-cluster"
  strategy = "cluster"
}

resource "aws_iam_role" "batch" {
  name               = "hpc-batch-service"
  assume_role_policy = data.aws_iam_policy_document.batch_assume.json
}

resource "aws_iam_role_policy_attachment" "batch" {
  role       = aws_iam_role.batch.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSBatchServiceRole"
}

resource "aws_iam_role" "instance" {
  name               = "hpc-batch-instance"
  assume_role_policy = data.aws_iam_policy_document.inst_assume.json
}

resource "aws_iam_role_policy_attachment" "instance" {
  role       = aws_iam_role.instance.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEC2ContainerServiceforEC2Role"
}

resource "aws_iam_instance_profile" "instance" {
  name = "hpc-batch-instance"
  role = aws_iam_role.instance.name
}

resource "aws_launch_template" "gpu" {
  name_prefix = "hpc-gpu-"

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size = 100
      volume_type = "gp3"
      encrypted   = true
    }
  }
}

resource "aws_batch_compute_environment" "gpu" {
  compute_environment_name_prefix = "hpc-gpu-"
  type                            = "MANAGED"
  service_role                    = aws_iam_role.batch.arn

  compute_resources {
    type                = "EC2"
    instance_type       = ["g5.xlarge"]
    min_vcpus           = 0
    max_vcpus           = 64
    subnets             = aws_subnet.hpc_private[*].id
    security_group_ids  = [aws_security_group.compute.id]
    instance_role       = aws_iam_instance_profile.instance.arn
    placement_group     = aws_placement_group.gpu.name
    allocation_strategy = "BEST_FIT_PROGRESSIVE"

    ec2_configuration {
      image_type = "ECS_AL2_NVIDIA"
    }

    launch_template {
      launch_template_id = aws_launch_template.gpu.id
      version            = "$Latest"
    }
  }

  lifecycle {
    create_before_destroy = true
  }

  depends_on = [aws_iam_role_policy_attachment.batch]
}

resource "aws_batch_job_queue" "gpu" {
  name     = "hpc-gpu"
  state    = "ENABLED"
  priority = 1

  compute_environment_order {
    order               = 1
    compute_environment = aws_batch_compute_environment.gpu.arn
  }
}

resource "aws_iam_role" "job" {
  name               = "hpc-batch-job"
  assume_role_policy = data.aws_iam_policy_document.job_assume.json
}

resource "aws_batch_job_definition" "train" {
  name = "hpc-gpu-train"
  type = "container"

  container_properties = jsonencode({
    image      = "nvcr.io/nvidia/pytorch:24.05-py3"
    command    = ["python", "/datasets/train.py"]
    jobRoleArn = aws_iam_role.job.arn
    resourceRequirements = [
      { type = "GPU", value = "1" },
      { type = "VCPU", value = "4" },
      { type = "MEMORY", value = "15000" }
    ]
    privileged = false
    volumes = [{
      name = "datasets"
      efsVolumeConfiguration = {
        fileSystemId      = aws_efs_file_system.datasets.id
        transitEncryption = "ENABLED"
        authorizationConfig = {
          accessPointId = aws_efs_access_point.datasets.id
          iam           = "ENABLED"
        }
      }
    }]
    mountPoints = [{ sourceVolume = "datasets", containerPath = "/datasets", readOnly = false }]
  })
}
