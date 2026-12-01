-- Detects a LiteLLM virtual key crossing a % of its max_budget and records it
-- in an outbox table. Pure PostgreSQL: no AWS calls happen inside LiteLLM's
-- spend-write transaction.
--
-- Everything lives in its own schema so LiteLLM's Prisma migrations never
-- touch (or drop) these objects.

CREATE SCHEMA IF NOT EXISTS budget_alerts;

-- Single-row settings table.
CREATE TABLE IF NOT EXISTS budget_alerts.settings (
  id           boolean PRIMARY KEY DEFAULT true CHECK (id),
  thresholds   int[]   NOT NULL DEFAULT '{50,75,90}',  -- percentages of max_budget
  lambda_arn   text,                              -- set by 002_dispatcher.sql
  max_attempts int     NOT NULL DEFAULT 10        -- dispatch attempts before giving up
);
INSERT INTO budget_alerts.settings DEFAULT VALUES ON CONFLICT DO NOTHING;

CREATE TABLE IF NOT EXISTS budget_alerts.outbox (
  id            bigserial PRIMARY KEY,
  token         text             NOT NULL,  -- LiteLLM stores the key hash, never sk-...
  key_alias     text,
  user_id       text,
  user_email    text,
  threshold_pct int              NOT NULL,
  spend         double precision NOT NULL,
  max_budget    double precision NOT NULL,
  period_key    text             NOT NULL,  -- budget_reset_at, or 'none'
  created_at    timestamptz      NOT NULL DEFAULT now(),
  dispatched_at timestamptz,
  attempts      int              NOT NULL DEFAULT 0,
  last_error    text,
  -- One alert per key, per threshold, per budget period.
  -- A write that crosses several thresholds at once produces one row for each.
  CONSTRAINT outbox_once_per_period UNIQUE (token, threshold_pct, period_key)
);

-- Upgrade path from the earlier "highest threshold only" version, which kept
-- lower thresholds as superseded_by rows that were never meant to be sent.
-- Close them out before dropping the column so they don't suddenly dispatch.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns
             WHERE table_schema = 'budget_alerts' AND table_name = 'outbox'
               AND column_name = 'superseded_by') THEN
    UPDATE budget_alerts.outbox
    SET dispatched_at = now(), last_error = 'superseded (not sent)'
    WHERE superseded_by IS NOT NULL AND dispatched_at IS NULL;
    ALTER TABLE budget_alerts.outbox DROP COLUMN superseded_by;
  END IF;
END $$;

DROP INDEX IF EXISTS budget_alerts.outbox_pending;
CREATE INDEX outbox_pending
  ON budget_alerts.outbox (id) WHERE dispatched_at IS NULL;

-- SECURITY DEFINER: runs as the owner of this function, so LiteLLM's DB user
-- needs no privileges on the budget_alerts schema.
CREATE OR REPLACE FUNCTION budget_alerts.on_key_spend_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = budget_alerts, public
AS $$
DECLARE
  v_thresholds int[];
  v_pct        int;
  v_limit      double precision;
  v_email      text;
BEGIN
  IF NEW.max_budget IS NULL OR NEW.max_budget <= 0 THEN
    RETURN NEW;
  END IF;

  -- Lowest first, so a multi-threshold jump queues (and sends) 50 → 75 → 90 in order.
  SELECT array_agg(t ORDER BY t) INTO v_thresholds
  FROM budget_alerts.settings, unnest(thresholds) AS t;

  FOREACH v_pct IN ARRAY v_thresholds LOOP
    v_limit := NEW.max_budget * v_pct / 100.0;

    -- Fire on the crossing, or when max_budget changes and spend is already above
    -- the new limit. The UNIQUE constraint dedups anything that slips through.
    IF NEW.spend >= v_limit
       AND (COALESCE(OLD.spend, 0) < v_limit OR OLD.max_budget IS DISTINCT FROM NEW.max_budget)
    THEN
      IF v_email IS NULL THEN
        SELECT u.user_email INTO v_email
        FROM public."LiteLLM_UserTable" u
        WHERE u.user_id = NEW.user_id;
      END IF;

      INSERT INTO budget_alerts.outbox
        (token, key_alias, user_id, user_email, threshold_pct, spend, max_budget, period_key)
      VALUES
        (NEW.token, NEW.key_alias, NEW.user_id, v_email, v_pct, NEW.spend, NEW.max_budget,
         COALESCE(NEW.budget_reset_at::text, 'none'))
      ON CONFLICT ON CONSTRAINT outbox_once_per_period DO NOTHING;
    END IF;
  END LOOP;

  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  -- Alerting must never break LiteLLM's spend write.
  RAISE WARNING 'budget_alerts trigger failed for key %: %', NEW.key_alias, SQLERRM;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS key_spend_budget_alert ON public."LiteLLM_VerificationToken";
CREATE TRIGGER key_spend_budget_alert
AFTER UPDATE OF spend, max_budget ON public."LiteLLM_VerificationToken"
FOR EACH ROW
WHEN (NEW.spend IS DISTINCT FROM OLD.spend OR NEW.max_budget IS DISTINCT FROM OLD.max_budget)
EXECUTE FUNCTION budget_alerts.on_key_spend_change();
