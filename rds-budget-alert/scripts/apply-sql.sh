#!/usr/bin/env bash
# Applies sql/ to the LiteLLM RDS instance. Idempotent; safe to re-run after upgrades.
#
# Required env:
#   PGHOST, PGUSER (rds_superuser), PGPASSWORD   standard libpq variables
#   LITELLM_DB   LiteLLM database name
#   LAMBDA_ARN   terraform output lambda_arn
# Optional env:
#   CRON_DB      database named by cron.database_name (default: postgres)
set -euo pipefail

: "${LITELLM_DB:?set LITELLM_DB}"
: "${LAMBDA_ARN:?set LAMBDA_ARN}"
CRON_DB="${CRON_DB:-postgres}"
SQL="$(cd "$(dirname "$0")/../sql" && pwd)"

run() { psql -X -q -v ON_ERROR_STOP=1 "$@"; }

run -d "$LITELLM_DB" -f "$SQL/000_extensions.sql"
run -d "$LITELLM_DB" -f "$SQL/001_outbox_and_trigger.sql"
run -d "$LITELLM_DB" -v lambda_arn="$LAMBDA_ARN" -f "$SQL/002_dispatcher.sql"
run -d "$CRON_DB" -v litellm_db="$LITELLM_DB" -f "$SQL/003_schedule.sql"

echo "Applied. Thresholds: $(run -d "$LITELLM_DB" -tAc 'SELECT thresholds FROM budget_alerts.settings')"
