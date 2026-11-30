variable "region" {
  type        = string
  description = "AWS region of the LiteLLM RDS instance."
}

variable "name" {
  type        = string
  default     = "budget-alert-mailer"
  description = "Name prefix for all resources."
}

variable "db_instance_identifier" {
  type        = string
  description = "Identifier of the existing RDS for PostgreSQL instance used by LiteLLM."
}

variable "cc_emails" {
  type        = list(string)
  default     = []
  description = "Copied on every alert; used as recipients when a key has no owner email (logged only for now)."
}

variable "create_lambda_vpc_endpoint" {
  type        = bool
  default     = false
  description = "Create a Lambda interface endpoint so a private RDS instance can reach Lambda without NAT."
}

variable "vpc_id" {
  type        = string
  default     = ""
  description = "VPC of the RDS instance (only when create_lambda_vpc_endpoint = true)."
}

variable "endpoint_subnet_ids" {
  type        = list(string)
  default     = []
  description = "Private subnets for the Lambda endpoint (only when create_lambda_vpc_endpoint = true)."
}

variable "rds_security_group_id" {
  type        = string
  default     = ""
  description = "Security group of the RDS instance; allowed to reach the endpoint on 443."
}

variable "alarm_sns_topic_arn" {
  type        = string
  default     = ""
  description = "Optional SNS topic for Lambda error / DLQ alarms."
}
