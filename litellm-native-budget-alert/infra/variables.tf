variable "region" {
  type        = string
  description = "AWS region for all resources."
}

variable "name" {
  type        = string
  default     = "litellm-budget-webhook"
  description = "Name prefix for all resources."
}

variable "sender_email" {
  type        = string
  default     = ""
  description = "SES From address. Empty = log-only: the Lambda writes the email to CloudWatch Logs instead of sending it."
}

variable "create_sender_identity" {
  type        = bool
  default     = true
  description = "Create the SES email identity for sender_email. Set false if the address or its domain is already verified."
}

variable "cc_emails" {
  type        = list(string)
  default     = []
  description = "Copied on every alert; used as recipients when a key has no owner email."
}

variable "dedup_ttl_hours" {
  type        = number
  default     = 24
  description = "One email per key, alert and budget within this window. 24 matches LiteLLM's own budget_alert_ttl."
}

variable "allowed_source_cidrs" {
  type        = list(string)
  default     = []
  description = "Optional allowlist of LiteLLM egress IPs (e.g. NAT gateway EIPs). Empty = any source with the secret URL."
}

variable "lambda_max_concurrency" {
  type        = number
  default     = 2
  description = "Maximum concurrent mailer invocations from SQS (minimum 2)."
}

variable "alarm_sns_topic_arn" {
  type        = string
  default     = ""
  description = "Optional SNS topic for the alarms."
}
