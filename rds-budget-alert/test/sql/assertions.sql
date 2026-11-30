-- Scenario tests for the trigger + dispatcher. Each block raises on failure.
\set ON_ERROR_STOP on

INSERT INTO public."LiteLLM_UserTable" VALUES
  ('alice', 'alice@example.com'),
  ('bob',   NULL);

INSERT INTO public."LiteLLM_VerificationToken" (token, key_alias, user_id, max_budget, budget_duration, budget_reset_at) VALUES
  ('hash-alice', 'alice-dev',   'alice', 100, '30d', '2026-12-01 00:00:00'),
  ('hash-bob',   'bob-dev',     'bob',   10,  NULL,  NULL),
  ('hash-nobud', 'no-budget',   'alice', NULL, NULL, NULL);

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
  ASSERT r.period_key = '2026-12-01 00:00:00', format('unexpected period_key %s', r.period_key);
END $$;

\echo '3. more spend in the same period -> no duplicate'
UPDATE public."LiteLLM_VerificationToken" SET spend = 75 WHERE token = 'hash-alice';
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

\echo '5. budget reset (spend=0, new budget_reset_at) -> alerts again next period'
UPDATE public."LiteLLM_VerificationToken"
SET spend = 0, budget_reset_at = '2026-12-31 00:00:00' WHERE token = 'hash-alice';
UPDATE public."LiteLLM_VerificationToken" SET spend = 60 WHERE token = 'hash-alice';
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM budget_alerts.outbox WHERE token = 'hash-alice') = 2, 'no alert in new period';
END $$;

\echo '6. key without max_budget -> ignored'
UPDATE public."LiteLLM_VerificationToken" SET spend = 1000 WHERE token = 'hash-nobud';
DO $$ BEGIN
  ASSERT NOT EXISTS (SELECT 1 FROM budget_alerts.outbox WHERE token = 'hash-nobud'), 'alerted without budget';
END $$;

\echo '7. lowering max_budget below 2x spend -> alert (no period key, no owner email)'
UPDATE public."LiteLLM_VerificationToken" SET spend = 4 WHERE token = 'hash-bob';
UPDATE public."LiteLLM_VerificationToken" SET max_budget = 8 WHERE token = 'hash-bob';
DO $$ DECLARE r budget_alerts.outbox; BEGIN
  SELECT * INTO r FROM budget_alerts.outbox WHERE token = 'hash-bob';
  ASSERT FOUND, 'expected alert after max_budget change';
  ASSERT r.period_key = 'none' AND r.user_email IS NULL, 'unexpected bob alert values';
END $$;

\echo '8. Lambda unreachable -> attempt recorded, retried on next run'
SET aws_stub.fail = 'on';
DO $$ BEGIN
  ASSERT budget_alerts.dispatch() = 0, 'nothing should dispatch while Lambda is down';
  ASSERT (SELECT bool_and(attempts = 1 AND last_error LIKE '%could not connect%')
          FROM budget_alerts.outbox WHERE dispatched_at IS NULL), 'failure not recorded';
END $$;
RESET aws_stub.fail;
DO $$ BEGIN
  ASSERT budget_alerts.dispatch() = 2, 'pending rows not retried';
  ASSERT NOT EXISTS (SELECT 1 FROM budget_alerts.outbox WHERE dispatched_at IS NULL), 'rows left pending';
END $$;

\echo '9. multiple thresholds -> one row per threshold crossed'
UPDATE budget_alerts.settings SET thresholds = '{50,80,100}';
INSERT INTO public."LiteLLM_VerificationToken" (token, key_alias, user_id, max_budget)
VALUES ('hash-multi', 'multi', 'alice', 10);
UPDATE public."LiteLLM_VerificationToken" SET spend = 9 WHERE token = 'hash-multi';
DO $$ BEGIN
  ASSERT (SELECT array_agg(threshold_pct ORDER BY threshold_pct) FROM budget_alerts.outbox
          WHERE token = 'hash-multi') = '{50,80}', 'expected 50 and 80 alerts';
END $$;
UPDATE budget_alerts.settings SET thresholds = '{50}';

\echo '10. trigger failure never blocks the LiteLLM spend write'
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
