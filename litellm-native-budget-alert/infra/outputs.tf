output "webhook_url" {
  description = "Set as LiteLLM's WEBHOOK_URL. Contains the path secret: treat it like a password."
  value       = "${aws_api_gateway_stage.v1.invoke_url}/hooks/${random_password.path_secret.result}"
  sensitive   = true
}

output "events_queue_url" {
  value = aws_sqs_queue.events.url
}

output "dlq_url" {
  value = aws_sqs_queue.dlq.url
}

output "dedup_table" {
  value = aws_dynamodb_table.dedup.name
}

output "lambda_name" {
  value = aws_lambda_function.mailer.function_name
}
