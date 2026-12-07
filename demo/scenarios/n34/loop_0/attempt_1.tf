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

resource "aws_kms_key" "mob" {
  description             = "Mobile linkage encryption"
  enable_key_rotation     = true
  deletion_window_in_days = 30
}

resource "aws_kms_key_policy" "mob" {
  key_id = aws_kms_key.mob.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "Root"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "Services"
        Effect    = "Allow"
        Principal = { Service = ["logs.ap-northeast-2.amazonaws.com", "lambda.amazonaws.com"] }
        Action    = ["kms:GenerateDataKey*", "kms:Decrypt", "kms:DescribeKey"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:SourceAccount" = data.aws_caller_identity.current.account_id } }
      }
    ]
  })
}

resource "aws_vpc" "mob" {
  cidr_block           = "10.34.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "mob-vpc" }
}

resource "aws_default_security_group" "mob" {
  vpc_id = aws_vpc.mob.id
}

resource "aws_subnet" "mob_private" {
  count             = 2
  vpc_id            = aws_vpc.mob.id
  cidr_block        = cidrsubnet(aws_vpc.mob.cidr_block, 8, 10 + count.index)
  availability_zone = ["ap-northeast-2a", "ap-northeast-2c"][count.index]
  tags              = { Name = "mob-private-${count.index}" }
}

resource "aws_route_table" "mob_private" {
  vpc_id = aws_vpc.mob.id
}

resource "aws_route_table_association" "mob_private" {
  count          = 2
  subnet_id      = aws_subnet.mob_private[count.index].id
  route_table_id = aws_route_table.mob_private.id
}

resource "aws_cognito_user_pool" "devices" {
  name                     = "mobile-workers"
  mfa_configuration        = "ON"
  auto_verified_attributes = ["email"]
  deletion_protection      = "ACTIVE"

  software_token_mfa_configuration {
    enabled = true
  }

  password_policy {
    minimum_length    = 12
    require_lowercase = true
    require_numbers   = true
    require_symbols   = true
    require_uppercase = true
  }

  user_pool_add_ons {
    advanced_security_mode = "ENFORCED"
  }
}

resource "aws_cognito_user_pool_client" "app" {
  name                          = "mobile-app"
  user_pool_id                  = aws_cognito_user_pool.devices.id
  generate_secret               = false
  prevent_user_existence_errors = "ENABLED"
  explicit_auth_flows           = ["ALLOW_USER_SRP_AUTH", "ALLOW_REFRESH_TOKEN_AUTH"]
}

data "aws_iam_policy_document" "public_sys_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "public_sys" {
  name               = "public-sys-role"
  assume_role_policy = data.aws_iam_policy_document.public_sys_assume.json
}

resource "aws_iam_role_policy_attachment" "public_sys_vpc" {
  role       = aws_iam_role.public_sys.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy_attachment" "public_sys_xray" {
  role       = aws_iam_role.public_sys.name
  policy_arn = "arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

resource "aws_iam_role_policy" "public_sys" {
  name = "public-sys-access"
  role = aws_iam_role.public_sys.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["sqs:SendMessage"]
        Resource = aws_sqs_queue.public_sys_dlq.arn
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = aws_kms_key.mob.arn
      }
    ]
  })
}

resource "aws_security_group" "public_sys_fn" {
  name        = "public-sys-fn-sg"
  description = "public system Lambda"
  vpc_id      = aws_vpc.mob.id
  egress {
    description     = "HTTPS inside VPC"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.mob.cidr_block]
  }
}

resource "aws_sqs_queue" "public_sys_dlq" {
  name              = "public-sys-dlq"
  kms_master_key_id = aws_kms_key.mob.arn
}

resource "aws_signer_signing_profile" "public_sys" {
  platform_id = "AWSLambda-SHA384-ECDSA"
  name_prefix = "public_sys"
}

resource "aws_lambda_code_signing_config" "public_sys" {
  allowed_publishers {
    signing_profile_version_arns = [aws_signer_signing_profile.public_sys.version_arn]
  }
  policies {
    untrusted_artifact_on_deployment = "Enforce"
  }
}

resource "aws_lambda_function" "public_sys" {
  function_name                  = "public-sys"
  role                           = aws_iam_role.public_sys.arn
  runtime                        = "python3.12"
  handler                        = "lambda_function.lambda_handler"
  filename                       = "lambda.zip"
  source_code_hash               = filebase64sha256("lambda.zip")
  timeout                        = 60
  reserved_concurrent_executions = 10
  kms_key_arn                    = aws_kms_key.mob.arn
  code_signing_config_arn        = aws_lambda_code_signing_config.public_sys.arn

  environment {
    variables = { DATA_ZONE = "public" }
  }

  vpc_config {
    subnet_ids         = aws_subnet.mob_private[*].id
    security_group_ids = [aws_security_group.public_sys_fn.id]
  }

  dead_letter_config {
    target_arn = aws_sqs_queue.public_sys_dlq.arn
  }

  tracing_config {
    mode = "Active"
  }
}

data "aws_iam_policy_document" "sensitive_sys_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "sensitive_sys" {
  name               = "sensitive-sys-role"
  assume_role_policy = data.aws_iam_policy_document.sensitive_sys_assume.json
}

resource "aws_iam_role_policy_attachment" "sensitive_sys_vpc" {
  role       = aws_iam_role.sensitive_sys.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
}

resource "aws_iam_role_policy_attachment" "sensitive_sys_xray" {
  role       = aws_iam_role.sensitive_sys.name
  policy_arn = "arn:aws:iam::aws:policy/AWSXRayDaemonWriteAccess"
}

resource "aws_iam_role_policy" "sensitive_sys" {
  name = "sensitive-sys-access"
  role = aws_iam_role.sensitive_sys.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["sqs:SendMessage"]
        Resource = aws_sqs_queue.sensitive_sys_dlq.arn
      },
      {
        Effect   = "Allow"
        Action   = ["kms:Decrypt", "kms:GenerateDataKey"]
        Resource = aws_kms_key.mob.arn
      }
    ]
  })
}

resource "aws_security_group" "sensitive_sys_fn" {
  name        = "sensitive-sys-fn-sg"
  description = "sensitive business system Lambda"
  vpc_id      = aws_vpc.mob.id
  egress {
    description     = "HTTPS inside VPC"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    cidr_blocks     = [aws_vpc.mob.cidr_block]
  }
}

resource "aws_sqs_queue" "sensitive_sys_dlq" {
  name              = "sensitive-sys-dlq"
  kms_master_key_id = aws_kms_key.mob.arn
}

resource "aws_signer_signing_profile" "sensitive_sys" {
  platform_id = "AWSLambda-SHA384-ECDSA"
  name_prefix = "sensitive_sys"
}

resource "aws_lambda_code_signing_config" "sensitive_sys" {
  allowed_publishers {
    signing_profile_version_arns = [aws_signer_signing_profile.sensitive_sys.version_arn]
  }
  policies {
    untrusted_artifact_on_deployment = "Enforce"
  }
}

resource "aws_lambda_function" "sensitive_sys" {
  function_name                  = "sensitive-sys"
  role                           = aws_iam_role.sensitive_sys.arn
  runtime                        = "python3.12"
  handler                        = "lambda_function.lambda_handler"
  filename                       = "lambda.zip"
  source_code_hash               = filebase64sha256("lambda.zip")
  timeout                        = 60
  reserved_concurrent_executions = 10
  kms_key_arn                    = aws_kms_key.mob.arn
  code_signing_config_arn        = aws_lambda_code_signing_config.sensitive_sys.arn

  environment {
    variables = { DATA_ZONE = "sensitive" }
  }

  vpc_config {
    subnet_ids         = aws_subnet.mob_private[*].id
    security_group_ids = [aws_security_group.sensitive_sys_fn.id]
  }

  dead_letter_config {
    target_arn = aws_sqs_queue.sensitive_sys_dlq.arn
  }

  tracing_config {
    mode = "Active"
  }
}

resource "aws_api_gateway_rest_api" "mobile" {
  name = "mobile-linkage"

  endpoint_configuration {
    types = ["REGIONAL"]
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_api_gateway_authorizer" "cognito" {
  name          = "cognito"
  rest_api_id   = aws_api_gateway_rest_api.mobile.id
  type          = "COGNITO_USER_POOLS"
  provider_arns = [aws_cognito_user_pool.devices.arn]
}

resource "aws_api_gateway_request_validator" "all" {
  name                        = "validate-body-and-params"
  rest_api_id                 = aws_api_gateway_rest_api.mobile.id
  validate_request_body       = true
  validate_request_parameters = true
}

locals {
  routes = {
    public    = aws_lambda_function.public_sys
    sensitive = aws_lambda_function.sensitive_sys
  }
}

resource "aws_api_gateway_resource" "route" {
  for_each    = local.routes
  rest_api_id = aws_api_gateway_rest_api.mobile.id
  parent_id   = aws_api_gateway_rest_api.mobile.root_resource_id
  path_part   = each.key
}

resource "aws_api_gateway_method" "route" {
  for_each             = local.routes
  rest_api_id          = aws_api_gateway_rest_api.mobile.id
  resource_id          = aws_api_gateway_resource.route[each.key].id
  http_method          = "POST"
  authorization        = "COGNITO_USER_POOLS"
  authorizer_id        = aws_api_gateway_authorizer.cognito.id
  request_validator_id = aws_api_gateway_request_validator.all.id
}

resource "aws_api_gateway_integration" "route" {
  for_each                = local.routes
  rest_api_id             = aws_api_gateway_rest_api.mobile.id
  resource_id             = aws_api_gateway_resource.route[each.key].id
  http_method             = aws_api_gateway_method.route[each.key].http_method
  integration_http_method = "POST"
  type                    = "AWS_PROXY"
  uri                     = each.value.invoke_arn
}

resource "aws_lambda_permission" "api" {
  for_each      = local.routes
  statement_id  = "AllowApiGateway"
  action        = "lambda:InvokeFunction"
  function_name = each.value.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_api_gateway_rest_api.mobile.execution_arn}/*/POST/${each.key}"
}

resource "aws_api_gateway_deployment" "mobile" {
  rest_api_id = aws_api_gateway_rest_api.mobile.id

  triggers = {
    redeploy = sha1(jsonencode([aws_api_gateway_integration.route, aws_api_gateway_method.route]))
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_cloudwatch_log_group" "api" {
  name              = "/apigw/mobile-linkage"
  retention_in_days = 365
}

resource "aws_api_gateway_client_certificate" "backend" {
  description = "Client certificate presented to backends"
}

resource "aws_api_gateway_stage" "prod" {
  stage_name            = "prod"
  rest_api_id           = aws_api_gateway_rest_api.mobile.id
  deployment_id         = aws_api_gateway_deployment.mobile.id
  xray_tracing_enabled  = true
  cache_cluster_enabled = true
  cache_cluster_size    = "0.5"
  client_certificate_id = aws_api_gateway_client_certificate.backend.id

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api.arn
    format = jsonencode({
      requestId = "$context.requestId"
      ip        = "$context.identity.sourceIp"
      user      = "$context.authorizer.claims.sub"
      route     = "$context.resourcePath"
      status    = "$context.status"
    })
  }
}

resource "aws_api_gateway_method_settings" "all" {
  rest_api_id = aws_api_gateway_rest_api.mobile.id
  stage_name  = aws_api_gateway_stage.prod.stage_name
  method_path = "*/*"

  settings {
    metrics_enabled      = true
    logging_level        = "INFO"
    data_trace_enabled   = false
    caching_enabled      = true
    cache_data_encrypted = true
  }
}

resource "aws_wafv2_web_acl" "api" {
  name  = "api-waf"
  scope = "REGIONAL"

  default_action {
    allow {}
  }

  rule {
    name     = "AWSManagedRulesCommonRuleSet"
    priority = 1
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesCommonRuleSet"
        vendor_name = "AWS"
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "AWSManagedRulesCommonRuleSet"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "AWSManagedRulesKnownBadInputsRuleSet"
    priority = 2
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesKnownBadInputsRuleSet"
        vendor_name = "AWS"
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "AWSManagedRulesKnownBadInputsRuleSet"
      sampled_requests_enabled   = true
    }
  }

  rule {
    name     = "AWSManagedRulesAnonymousIpList"
    priority = 3
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesAnonymousIpList"
        vendor_name = "AWS"
      }
    }
    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "AWSManagedRulesAnonymousIpList"
      sampled_requests_enabled   = true
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "api-waf"
    sampled_requests_enabled   = true
  }
}

resource "aws_cloudwatch_log_group" "api_waf" {
  name              = "aws-waf-logs-api"
  retention_in_days = 365
}

resource "aws_wafv2_web_acl_logging_configuration" "api" {
  resource_arn            = aws_wafv2_web_acl.api.arn
  log_destination_configs = [aws_cloudwatch_log_group.api_waf.arn]
}

resource "aws_wafv2_web_acl_association" "api" {
  resource_arn = aws_api_gateway_stage.prod.arn
  web_acl_arn  = aws_wafv2_web_acl.api.arn
}
