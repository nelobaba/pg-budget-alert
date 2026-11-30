locals {
  alarm_actions = var.alarm_sns_topic_arn == "" ? [] : [var.alarm_sns_topic_arn]
}

# ---------------------------------------------------------------------------
# Mailer Lambda
# ---------------------------------------------------------------------------

# Build first: (cd ../lambda && npm ci && npm run build)
# The function has no runtime dependencies, so no node_modules are packaged.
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

# Log-only for now. When switching to SES, add ses:SendEmail on the SES identity
# (condition ses:FromAddress = sender) to this policy.
resource "aws_iam_role_policy" "mailer" {
  name = "dead-letter"
  role = aws_iam_role.mailer.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "sqs:SendMessage"
      Resource = aws_sqs_queue.dlq.arn
    }]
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
  timeout          = 15
  memory_size      = 128

  environment {
    variables = {
      CC_EMAILS = join(",", var.cc_emails)
    }
  }

  depends_on = [aws_cloudwatch_log_group.mailer, aws_iam_role_policy_attachment.mailer_logs]
}

# RDS invokes with InvocationType=Event; Lambda retries, then parks the event here.
resource "aws_sqs_queue" "dlq" {
  name                      = "${var.name}-dlq"
  message_retention_seconds = 1209600 # 14 days
  sqs_managed_sse_enabled   = true
}

resource "aws_lambda_function_event_invoke_config" "mailer" {
  function_name                = aws_lambda_function.mailer.function_name
  maximum_retry_attempts       = 2
  maximum_event_age_in_seconds = 3600

  destination_config {
    on_failure {
      destination = aws_sqs_queue.dlq.arn
    }
  }
}

# ---------------------------------------------------------------------------
# Let the RDS instance invoke the mailer (aws_lambda extension)
# ---------------------------------------------------------------------------

resource "aws_iam_role" "rds_invoke" {
  name = "${var.name}-rds-invoke"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "rds.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "rds_invoke" {
  name = "invoke-mailer"
  role = aws_iam_role.rds_invoke.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "lambda:InvokeFunction"
      Resource = aws_lambda_function.mailer.arn
    }]
  })
}

# Aurora: use aws_rds_cluster_role_association instead.
resource "aws_db_instance_role_association" "lambda" {
  db_instance_identifier = var.db_instance_identifier
  feature_name           = "Lambda"
  role_arn               = aws_iam_role.rds_invoke.arn
}

# ---------------------------------------------------------------------------
# Optional: private path from RDS to Lambda.
# Also requires rds.custom_dns_resolution = 1 in the DB parameter group (see README).
# ---------------------------------------------------------------------------

resource "aws_security_group" "lambda_endpoint" {
  count       = var.create_lambda_vpc_endpoint ? 1 : 0
  name        = "${var.name}-lambda-endpoint"
  description = "Lambda interface endpoint, reachable from the LiteLLM RDS instance"
  vpc_id      = var.vpc_id

  ingress {
    description     = "HTTPS from RDS"
    from_port       = 443
    to_port         = 443
    protocol        = "tcp"
    security_groups = [var.rds_security_group_id]
  }
}

resource "aws_vpc_endpoint" "lambda" {
  count               = var.create_lambda_vpc_endpoint ? 1 : 0
  vpc_id              = var.vpc_id
  service_name        = "com.amazonaws.${var.region}.lambda"
  vpc_endpoint_type   = "Interface"
  subnet_ids          = var.endpoint_subnet_ids
  security_group_ids  = [aws_security_group.lambda_endpoint[0].id]
  private_dns_enabled = true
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
