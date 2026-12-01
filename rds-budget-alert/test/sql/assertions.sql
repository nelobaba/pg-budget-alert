-- Scenario tests for the trigger + dispatcher (default thresholds 50/75/90).
-- Each block raises on failure.
\set ON_ERROR_STOP on

INSERT INTO public."LiteLLM_UserTable" VALUES
  ('alice', 'alice@example.com'),
  ('bob',   NULL);

INSERT INTO public."LiteLLM_VerificationToken" (token, key_alias, user_id, max_budget, budget_duration, budget_reset_at) VALUES
  ('hash-alice', 'alice-dev',   'alice', 100, '30d', '2026-12-01 00:00:00'),
  ('hash-bob',   'bob-dev',     'bob',   10,  NULL,  NULL),
  ('hash-nobud', 'no-budget',   'alice', NULL, NULL, NULL);

\echo '0. default thresholds are 50/75/90'
DO $$ BEGIN
  ASSERT (SELECT thresholds FROM budget_alerts.settings) = '{50,75,90}', 'unexpected default thresholds';
END $$;

\echo '1. below 50% -> no alert'
UPDATE public."LiteLLM_VerificationToken" SET spend = 49.99 WHERE token = 'hash-alice';
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM budget_alerts.outbox) = 0, 'expected no outbox rows below threshold';
END $$;

\echo '2. crossing 50% -> exactly one alert with owner email'
UPDATE public."LiteLLM_VerificationToken" SET spend = 50 WHERE token = 'hash-alice';
DO $$ DECLARE r budget_alerts.outbox; BEGIN
  ASSERT (SELECT count(*) FROM budget_alerts.outbox) = 1, 'expected one outbox row';
  SELECT * INTO r FROM budget_alerts.outbox;
  ASSERT r.user_email = 'alice@example.com', 'owner email not resolved';
  ASSERT r.threshold_pct = 50 AND r.spend = 50 AND r.max_budget = 100, 'wrong alert values';
  ASSERT r.superseded_by IS NULL, 'single crossing must not be superseded';
  ASSERT r.period_key = '2026-12-01 00:00:00', format('unexpected period_key %s', r.period_key);
END $$;

\echo '3. more spend below the next threshold -> no duplicate'
UPDATE public."LiteLLM_VerificationToken" SET spend = 60 WHERE token = 'hash-alice';
UPDATE public."LiteLLM_VerificationToken" SET spend = spend + 1 WHERE token = 'hash-alice';
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM budget_alerts.outbox) = 1, 'duplicate alert in same period';
END $$;

\echo '4. dispatch -> async Lambda invoke with the alert payload'
DO $$ DECLARE sent int; inv aws_lambda.invocations; BEGIN
  sent := budget_alerts.dispatch();
  ASSERT sent = 1, format('expected 1 dispatched, got %s', sent);
  SELECT * INTO inv FROM aws_lambda.invocations;
  ASSERT inv.invocation_type = 'Event', 'invoke must be asynchronous';
  ASSERT inv.function_name = 'arn:aws:lambda:us-east-1:111122223333:function:budget-alert-mailer', 'wrong function';
  ASSERT inv.payload->>'user_email' = 'alice@example.com', 'payload missing email';
  ASSERT (inv.payload->>'threshold_pct')::int = 50, 'payload missing threshold';
  ASSERT inv.payload->>'token' IS NULL, 'key hash must not be sent to Lambda';
  ASSERT (SELECT dispatched_at IS NOT NULL FROM budget_alerts.outbox), 'row not marked dispatched';
  ASSERT budget_alerts.dispatch() = 0, 'already-dispatched row sent again';
END $$;

\echo '5. stepping through 75% then 90% -> one alert each'
UPDATE public."LiteLLM_VerificationToken" SET spend = 76 WHERE token = 'hash-alice';
UPDATE public."LiteLLM_VerificationToken" SET spend = 91 WHERE token = 'hash-alice';
DO $$ BEGIN
  ASSERT (SELECT array_agg(threshold_pct ORDER BY threshold_pct) FROM budget_alerts.outbox
          WHERE token = 'hash-alice' AND superseded_by IS NULL) = '{50,75,90}', 'expected 50, 75, 90 alerts';
  ASSERT budget_alerts.dispatch() = 2, 'expected the 75 and 90 alerts to dispatch';
  ASSERT (SELECT array_agg((payload->>'threshold_pct')::int ORDER BY id) FROM aws_lambda.invocations)
         = '{50,75,90}', 'unexpected invocation order';
END $$;

\echo '6. budget reset (spend=0, new budget_reset_at) -> alerts again next period'
UPDATE public."LiteLLM_VerificationToken"
SET spend = 0, budget_reset_at = '2026-12-31 00:00:00' WHERE token = 'hash-alice';
UPDATE public."LiteLLM_VerificationToken" SET spend = 60 WHERE token = 'hash-alice';
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM budget_alerts.outbox
          WHERE token = 'hash-alice' AND period_key = '2026-12-31 00:00:00') = 1, 'no alert in new period';
END $$;

\echo '7. key without max_budget -> ignored'
UPDATE public."LiteLLM_VerificationToken" SET spend = 1000 WHERE token = 'hash-nobud';
DO $$ BEGIN
  ASSERT NOT EXISTS (SELECT 1 FROM budget_alerts.outbox WHERE token = 'hash-nobud'), 'alerted without budget';
END $$;

\echo '8. lowering max_budget below 2x spend -> 50% alert (no period key, no owner email)'
UPDATE public."LiteLLM_VerificationToken" SET spend = 4 WHERE token = 'hash-bob';
UPDATE public."LiteLLM_VerificationToken" SET max_budget = 8 WHERE token = 'hash-bob';
DO $$ DECLARE r budget_alerts.outbox; BEGIN
  SELECT * INTO r FROM budget_alerts.outbox WHERE token = 'hash-bob';
  ASSERT FOUND, 'expected alert after max_budget change';
  ASSERT r.threshold_pct = 50 AND r.period_key = 'none' AND r.user_email IS NULL, 'unexpected bob alert values';
END $$;

\echo '9. Lambda unreachable -> attempt recorded, retried on next run'
SET aws_stub.fail = 'on';
DO $$ BEGIN
  ASSERT budget_alerts.dispatch() = 0, 'nothing should dispatch while Lambda is down';
  ASSERT (SELECT count(*) FROM budget_alerts.outbox WHERE dispatched_at IS NULL) = 2, 'expected 2 pending rows';
  ASSERT (SELECT bool_and(attempts = 1 AND last_error LIKE '%could not connect%')
          FROM budget_alerts.outbox WHERE dispatched_at IS NULL), 'failure not recorded';
END $$;
RESET aws_stub.fail;
DO $$ BEGIN
  ASSERT budget_alerts.dispatch() = 2, 'pending rows not retried';
  ASSERT NOT EXISTS (SELECT 1 FROM budget_alerts.outbox WHERE dispatched_at IS NULL), 'rows left pending';
END $$;

\echo '10. one write jumping past 50/75/90 -> only the 90% alert is sent'
INSERT INTO public."LiteLLM_VerificationToken" (token, key_alias, user_id, max_budget)
VALUES ('hash-jump', 'jump', 'alice', 10);
UPDATE public."LiteLLM_VerificationToken" SET spend = 9.5 WHERE token = 'hash-jump';
DO $$ DECLARE before bigint; BEGIN
  ASSERT (SELECT array_agg(threshold_pct || ':' || coalesce(superseded_by::text, '-') ORDER BY threshold_pct)
          FROM budget_alerts.outbox WHERE token = 'hash-jump') = '{50:90,75:90,90:-}',
         'expected 50 and 75 superseded by 90';
  before := (SELECT max(id) FROM aws_lambda.invocations);
  ASSERT budget_alerts.dispatch() = 1, 'only the highest threshold should dispatch';
  ASSERT (SELECT (payload->>'threshold_pct')::int FROM aws_lambda.invocations WHERE id > before) = 90,
         'dispatched the wrong threshold';
  ASSERT budget_alerts.dispatch() = 0, 'superseded rows must never dispatch';
END $$;
UPDATE public."LiteLLM_VerificationToken" SET spend = 9.9 WHERE token = 'hash-jump';
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM budget_alerts.outbox WHERE token = 'hash-jump') = 3,
         'lower thresholds re-fired after being superseded';
END $$;

\echo '11. thresholds are configurable'
UPDATE budget_alerts.settings SET thresholds = '{80}';
INSERT INTO public."LiteLLM_VerificationToken" (token, key_alias, user_id, max_budget)
VALUES ('hash-custom', 'custom', 'alice', 10);
UPDATE public."LiteLLM_VerificationToken" SET spend = 7 WHERE token = 'hash-custom';
UPDATE public."LiteLLM_VerificationToken" SET spend = 8 WHERE token = 'hash-custom';
DO $$ BEGIN
  ASSERT (SELECT array_agg(threshold_pct) FROM budget_alerts.outbox WHERE token = 'hash-custom') = '{80}',
         'expected only the configured 80% alert';
END $$;
UPDATE budget_alerts.settings SET thresholds = '{50,75,90}';

\echo '12. trigger failure never blocks the LiteLLM spend write'
INSERT INTO public."LiteLLM_VerificationToken" (token, key_alias, user_id, max_budget)
VALUES ('hash-broken', 'broken', 'alice', 10);
ALTER TABLE budget_alerts.outbox RENAME TO outbox_broken;
UPDATE public."LiteLLM_VerificationToken" SET spend = 6 WHERE token = 'hash-broken';  -- expect WARNING
ALTER TABLE budget_alerts.outbox_broken RENAME TO outbox;
DO $$ BEGIN
  ASSERT (SELECT spend FROM public."LiteLLM_VerificationToken" WHERE token = 'hash-broken') = 6,
    'spend write was blocked by the trigger';
END $$;

\echo 'ALL SQL TESTS PASSED'
