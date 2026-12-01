data "aws_caller_identity" "current" {}

locals {
  account_id    = data.aws_caller_identity.current.account_id
  alarm_actions = var.alarm_sns_topic_arn == "" ? [] : [var.alarm_sns_topic_arn]
  send_email    = var.sender_email != ""
}

# ---------------------------------------------------------------------------
# Webhook receiver: API Gateway → SQS (no Lambda in the request path)
# ---------------------------------------------------------------------------

# LiteLLM's webhook can't send auth headers, so the URL itself is the secret:
# only POST /hooks/<path_secret> exists. Optionally also allowlist LiteLLM's
# egress IPs with allowed_source_cidrs.
resource "random_password" "path_secret" {
  length  = 40
  special = false
}

resource "aws_api_gateway_rest_api" "webhook" {
  name        = var.name
  description = "Receives LiteLLM budget webhooks and queues them in SQS"
  endpoint_configuration {
    types = ["REGIONAL"]
  }
}

resource "aws_api_gateway_resource" "hooks" {
  rest_api_id = aws_api_gateway_rest_api.webhook.id
  parent_id   = aws_api_gateway_rest_api.webhook.root_resource_id
  path_part   = "hooks"
}

resource "aws_api_gateway_resource" "secret" {
  rest_api_id = aws_api_gateway_rest_api.webhook.id
  parent_id   = aws_api_gateway_resource.hooks.id
  path_part   = random_password.path_secret.result
}

# Rejects bodies that aren't a LiteLLM event with 400 before they reach the queue.
resource "aws_api_gateway_model" "event" {
  rest_api_id  = aws_api_gateway_rest_api.webhook.id
  name         = "LiteLLMWebhookEvent"
  content_type = "application/json"
  schema = jsonencode({
    "$schema"  = "http://json-schema.org/draft-04/schema#"
    type       = "object"
    required   = ["event", "spend"]
    properties = { event = { type = "string" }, spend = { type = "number" } }
  })
}

resource "aws_api_gateway_request_validator" "body" {
  rest_api_id           = aws_api_gateway_rest_api.webhook.id
  name                  = "body"
  validate_request_body = true
}

resource "aws_api_gateway_method" "post" {
  rest_api_id          = aws_api_gateway_rest_api.webhook.id
  resource_id          = aws_api_gateway_resource.secret.id
  http_method          = "POST"
  authorization        = "NONE"
  request_validator_id = aws_api_gateway_request_validator.body.id
  request_models       = { "application/json" = aws_api_gateway_model.event.name }
}

resource "aws_iam_role" "apigw_sqs" {
  name = "${var.name}-apigw-sqs"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "apigateway.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "apigw_sqs" {
  name = "send-to-queue"
  role = aws_iam_role.apigw_sqs.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "sqs:SendMessage"
      Resource = aws_sqs_queue.events.arn
    }]
  })
}

# Direct service integration: the raw webhook body becomes the SQS message body.
resource "aws_api_gateway_integration" "sqs" {
  rest_api_id             = aws_api_gateway_rest_api.webhook.id
  resource_id             = aws_api_gateway_resource.secret.id
  http_method             = aws_api_gateway_method.post.http_method
  type                    = "AWS"
  integration_http_method = "POST"
  uri                     = "arn:aws:apigateway:${var.region}:sqs:path/${local.account_id}/${aws_sqs_queue.events.name}"
  credentials             = aws_iam_role.apigw_sqs.arn
  passthrough_behavior    = "NEVER"

  request_parameters = {
    "integration.request.header.Content-Type" = "'application/x-www-form-urlencoded'"
  }
  request_templates = {
    "application/json" = "Action=SendMessage&MessageBody=$util.urlEncode($input.body)"
  }
}

resource "aws_api_gateway_method_response" "ok" {
  rest_api_id = aws_api_gateway_rest_api.webhook.id
  resource_id = aws_api_gateway_resource.secret.id
  http_method = aws_api_gateway_method.post.http_method
  status_code = "200"
}

resource "aws_api_gateway_method_response" "error" {
  rest_api_id = aws_api_gateway_rest_api.webhook.id
  resource_id = aws_api_gateway_resource.secret.id
  http_method = aws_api_gateway_method.post.http_method
  status_code = "500"
}

# LiteLLM treats only HTTP 200 as success, so answer 200 once SQS has the message.
resource "aws_api_gateway_integration_response" "ok" {
  rest_api_id        = aws_api_gateway_rest_api.webhook.id
  resource_id        = aws_api_gateway_resource.secret.id
  http_method        = aws_api_gateway_method.post.http_method
  status_code        = aws_api_gateway_method_response.ok.status_code
  response_templates = { "application/json" = jsonencode({ accepted = true }) }
  depends_on         = [aws_api_gateway_integration.sqs]
}

# If SQS refuses the message, fail loudly. LiteLLM then doesn't mark the alert
# as sent and tries again on the key's next request.
resource "aws_api_gateway_integration_response" "error" {
  rest_api_id        = aws_api_gateway_rest_api.webhook.id
  resource_id        = aws_api_gateway_resource.secret.id
  http_method        = aws_api_gateway_method.post.http_method
  status_code        = aws_api_gateway_method_response.error.status_code
  selection_pattern  = "[45]\\d{2}"
  response_templates = { "application/json" = jsonencode({ accepted = false }) }
  depends_on         = [aws_api_gateway_integration.sqs]
}

resource "aws_api_gateway_rest_api_policy" "allowlist" {
  count       = length(var.allowed_source_cidrs) > 0 ? 1 : 0
  rest_api_id = aws_api_gateway_rest_api.webhook.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = "*"
      Action    = "execute-api:Invoke"
      Resource  = "${aws_api_gateway_rest_api.webhook.execution_arn}/*"
      Condition = { IpAddress = { "aws:SourceIp" = var.allowed_source_cidrs } }
    }]
  })
}

resource "aws_api_gateway_deployment" "webhook" {
  rest_api_id = aws_api_gateway_rest_api.webhook.id

  triggers = {
    redeploy = sha1(jsonencode([
      aws_api_gateway_resource.secret.id,
      aws_api_gateway_method.post,
      aws_api_gateway_model.event.schema,
      aws_api_gateway_integration.sqs,
      aws_api_gateway_integration_response.ok,
      aws_api_gateway_integration_response.error,
      var.allowed_source_cidrs,
    ]))
  }

  lifecycle {
    create_before_destroy = true
  }

  depends_on = [aws_api_gateway_rest_api_policy.allowlist]
}

resource "aws_api_gateway_stage" "v1" {
  rest_api_id   = aws_api_gateway_rest_api.webhook.id
  deployment_id = aws_api_gateway_deployment.webhook.id
  stage_name    = "v1"
}

resource "aws_api_gateway_method_settings" "all" {
  rest_api_id = aws_api_gateway_rest_api.webhook.id
  stage_name  = aws_api_gateway_stage.v1.stage_name
  method_path = "*/*"

  settings {
    metrics_enabled        = true
    throttling_burst_limit = 50
    throttling_rate_limit  = 20
  }
}

# ---------------------------------------------------------------------------
# Queue: buffers webhooks so a slow or failing mailer never pushes back on LiteLLM
# ---------------------------------------------------------------------------

resource "aws_sqs_queue" "dlq" {
  name                      = "${var.name}-dlq"
  message_retention_seconds = 1209600 # 14 days
  sqs_managed_sse_enabled   = true
}

resource "aws_sqs_queue" "events" {
  name                       = "${var.name}-events"
  visibility_timeout_seconds = 180    # 6 × the Lambda timeout
  message_retention_seconds  = 345600 # 4 days
  sqs_managed_sse_enabled    = true

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.dlq.arn
    maxReceiveCount     = 5
  })
}

# ---------------------------------------------------------------------------
# Dedup table: LiteLLM only dedups in memory per replica, so duplicates arrive
# ---------------------------------------------------------------------------

resource "aws_dynamodb_table" "dedup" {
  name         = "${var.name}-dedup"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "pk"

  attribute {
    name = "pk"
    type = "S"
  }

  ttl {
    attribute_name = "expires_at"
    enabled        = true
  }
}

# ---------------------------------------------------------------------------
# Mailer Lambda
# ---------------------------------------------------------------------------

# Build first: (cd ../lambda && npm ci && npm run build)
# The AWS SDK comes with the runtime, so no node_modules are packaged.
data "archive_file" "mailer" {
  type        = "zip"
  source_dir  = "${path.module}/../lambda/build/src"
  output_path = "${path.module}/.build/mailer.zip"
}

resource "aws_iam_role" "mailer" {
  name = "${var.name}-lambda"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "mailer_logs" {
  role       = aws_iam_role.mailer.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "mailer" {
  name = "mailer"
  role = aws_iam_role.mailer.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = concat(
      [
        {
          Effect   = "Allow"
          Action   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:GetQueueAttributes"]
          Resource = aws_sqs_queue.events.arn
        },
        {
          Effect   = "Allow"
          Action   = ["dynamodb:PutItem", "dynamodb:DeleteItem"]
          Resource = aws_dynamodb_table.dedup.arn
        },
      ],
      # In the SES sandbox, SendEmail is also authorized against each recipient's
      # identity, hence identity/*. The condition pins the sender.
      local.send_email ? [{
        Effect    = "Allow"
        Action    = "ses:SendEmail"
        Resource  = "arn:aws:ses:${var.region}:${local.account_id}:identity/*"
        Condition = { StringEquals = { "ses:FromAddress" = var.sender_email } }
      }] : [],
    )
  })
}

resource "aws_cloudwatch_log_group" "mailer" {
  name              = "/aws/lambda/${var.name}"
  retention_in_days = 30
}

resource "aws_lambda_function" "mailer" {
  function_name    = var.name
  role             = aws_iam_role.mailer.arn
  runtime          = "nodejs22.x"
  architectures    = ["arm64"]
  handler          = "handler.handler"
  filename         = data.archive_file.mailer.output_path
  source_code_hash = data.archive_file.mailer.output_base64sha256
  timeout          = 30
  memory_size      = 256

  environment {
    variables = {
      SENDER_EMAIL      = var.sender_email
      CC_EMAILS         = join(",", var.cc_emails)
      DEDUP_TABLE       = aws_dynamodb_table.dedup.name
      DEDUP_TTL_SECONDS = tostring(var.dedup_ttl_hours * 3600)
    }
  }

  depends_on = [aws_cloudwatch_log_group.mailer, aws_iam_role_policy_attachment.mailer_logs]
}

resource "aws_lambda_event_source_mapping" "events" {
  event_source_arn        = aws_sqs_queue.events.arn
  function_name           = aws_lambda_function.mailer.arn
  batch_size              = 10
  function_response_types = ["ReportBatchItemFailures"]

  # Keeps the send rate within SES limits (1/s in the sandbox).
  scaling_config {
    maximum_concurrency = var.lambda_max_concurrency
  }

  depends_on = [aws_iam_role_policy.mailer]
}

# ---------------------------------------------------------------------------
# SES sender identity (sandbox: AWS emails a verification link to this address)
# ---------------------------------------------------------------------------

resource "aws_sesv2_email_identity" "sender" {
  count          = local.send_email && var.create_sender_identity ? 1 : 0
  email_identity = var.sender_email
}

# ---------------------------------------------------------------------------
# Alarms
# ---------------------------------------------------------------------------

resource "aws_cloudwatch_metric_alarm" "mailer_errors" {
  alarm_name          = "${var.name}-errors"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = aws_lambda_function.mailer.function_name }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "dlq_depth" {
  alarm_name          = "${var.name}-dlq-not-empty"
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = aws_sqs_queue.dlq.name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "queue_age" {
  alarm_name          = "${var.name}-queue-backlog"
  alarm_description   = "Webhooks waiting more than 5 minutes: the mailer is down or throttled"
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateAgeOfOldestMessage"
  dimensions          = { QueueName = aws_sqs_queue.events.name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 300
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}

resource "aws_cloudwatch_metric_alarm" "api_5xx" {
  alarm_name          = "${var.name}-api-5xx"
  alarm_description   = "API Gateway couldn't queue a webhook"
  namespace           = "AWS/ApiGateway"
  metric_name         = "5XXError"
  dimensions          = { ApiName = aws_api_gateway_rest_api.webhook.name, Stage = aws_api_gateway_stage.v1.stage_name }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = local.alarm_actions
}
