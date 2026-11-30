-- RDS / Aurora PostgreSQL only. Run as rds_superuser in the LiteLLM database.
-- Requires the RDS instance to have an IAM role associated with feature "Lambda"
-- (see infra/) and a network path to Lambda (VPC endpoint or NAT).

CREATE EXTENSION IF NOT EXISTS aws_lambda CASCADE;  -- also installs aws_commons
