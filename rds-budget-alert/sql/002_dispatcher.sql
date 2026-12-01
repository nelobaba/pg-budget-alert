-- Sends pending outbox rows to the mailer Lambda via aws_lambda.invoke (async).
-- Usage: psql -v lambda_arn=arn:aws:lambda:<region>:<acct>:function:<name> -f 002_dispatcher.sql

UPDATE budget_alerts.settings SET lambda_arn = :'lambda_arn';

-- The JSON contract consumed by lambda/src/alert.ts. The key hash is not sent.
CREATE OR REPLACE FUNCTION budget_alerts.payload(r budget_alerts.outbox)
RETURNS json
LANGUAGE sql
STABLE
AS $$
  SELECT json_build_object(
    'outbox_id',     r.id,
    'key_alias',     r.key_alias,
    'user_id',       r.user_id,
    'user_email',    r.user_email,
    'threshold_pct', r.threshold_pct,
    'spend',         r.spend,
    'max_budget',    r.max_budget,
    'period_key',    r.period_key
  );
$$;

CREATE OR REPLACE FUNCTION budget_alerts.dispatch(batch_size int DEFAULT 100)
RETURNS int
LANGUAGE plpgsql
AS $$
DECLARE
  s      budget_alerts.settings%ROWTYPE;
  fn     aws_commons._lambda_function_arn_1;
  r      budget_alerts.outbox%ROWTYPE;
  status int;
  sent   int := 0;
BEGIN
  SELECT * INTO s FROM budget_alerts.settings;
  IF s.lambda_arn IS NULL THEN
    RAISE EXCEPTION 'budget_alerts.settings.lambda_arn is not set';
  END IF;
  fn := aws_commons.create_lambda_function_arn(s.lambda_arn);

  FOR r IN
    SELECT * FROM budget_alerts.outbox
    WHERE dispatched_at IS NULL AND superseded_by IS NULL AND attempts < s.max_attempts
    ORDER BY id
    LIMIT batch_size
    FOR UPDATE SKIP LOCKED
  LOOP
    BEGIN
      -- 'Event' = asynchronous invoke; Lambda queues it and returns 202.
      -- From here Lambda owns retries and the on-failure destination.
      SELECT i.status_code INTO status
      FROM aws_lambda.invoke(fn, budget_alerts.payload(r), 'Event') i;

      IF status IS DISTINCT FROM 202 THEN
        RAISE EXCEPTION 'Lambda invoke returned status %', status;
      END IF;

      UPDATE budget_alerts.outbox
      SET dispatched_at = now(), attempts = attempts + 1, last_error = NULL
      WHERE id = r.id;
      sent := sent + 1;
    EXCEPTION WHEN OTHERS THEN
      UPDATE budget_alerts.outbox
      SET attempts = attempts + 1, last_error = left(SQLERRM, 500)
      WHERE id = r.id;
    END;
  END LOOP;

  RETURN sent;
END;
$$;
