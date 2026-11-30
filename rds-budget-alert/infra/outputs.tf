output "lambda_arn" {
  description = "Pass to scripts/apply-sql.sh as LAMBDA_ARN."
  value       = aws_lambda_function.mailer.arn
}

output "rds_invoke_role_arn" {
  value = aws_iam_role.rds_invoke.arn
}

output "dlq_url" {
  value = aws_sqs_queue.dlq.url
}
