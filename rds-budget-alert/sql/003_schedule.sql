-- Schedules the dispatcher with pg_cron. Run in the database named by the
-- cron.database_name parameter (default: postgres), as rds_superuser.
-- Usage: psql -d postgres -v litellm_db=<litellm database> -f 003_schedule.sql
--
-- Prerequisite (parameter group, then reboot): shared_preload_libraries includes pg_cron.

CREATE EXTENSION IF NOT EXISTS pg_cron;

-- Re-running is safe: pg_cron upserts jobs by name.
SELECT cron.schedule_in_database(
  'budget-alert-dispatch',
  '30 seconds',                         -- pg_cron >= 1.5; use '* * * * *' on older versions
  'SELECT budget_alerts.dispatch()',
  :'litellm_db'
);

SELECT cron.schedule_in_database(
  'budget-alert-outbox-cleanup',
  '17 3 * * *',                         -- daily, 03:17 UTC
  $$DELETE FROM budget_alerts.outbox
    WHERE created_at < now() - interval '90 days'
      AND (dispatched_at IS NOT NULL OR superseded_by IS NOT NULL)$$,
  :'litellm_db'
);
