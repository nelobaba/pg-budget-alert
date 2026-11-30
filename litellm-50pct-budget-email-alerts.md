# Emailing Key Owners at 50% of Budget: LiteLLM Native vs RDS Trigger

Goal: when a LiteLLM virtual key's `spend` reaches **50% of its `max_budget`**, email the key owner (and optionally others).

This document covers two approaches and compares them with the scheduled poller in [`budget-alert-architecture.md`](budget-alert-architecture.md):

- **Part A: LiteLLM native email alerts.** Configuration only, no new infrastructure.
- **Part B: RDS (PostgreSQL) trigger → Lambda → SES.** Event-driven and runs outside LiteLLM.

> Verified against the LiteLLM source (`main` @ `3a7ccf9`, 2026-11-30) and the AWS RDS docs. Line references point to that commit. Check that your deployed LiteLLM version has `max_budget_alert_emails` support. Older releases only had a fixed 80% alert.

---

## Part A: LiteLLM native email alerts

### A.1 How it works (from the source)

| Aspect | Behavior |
|---|---|
| Where the check runs | During **request authentication** (`litellm/proxy/auth/host/steps/budgets.py` → `virtual_key_max_budget_alert_check` in `auth_checks.py`). It runs when the key makes a request, not on a schedule. |
| Spend used | The key's `spend` as LiteLLM sees it at auth time. Spend is flushed to the DB in batches (`PROXY_BATCH_WRITE_AT`, default 10 s), so the alert fires on the first request *after* spend crosses 50%. |
| Thresholds | Either per key / global via `max_budget_alert_emails` (any % list, e.g. 50/80/100), or one global % via `EMAIL_BUDGET_ALERT_MAX_SPEND_ALERT_PERCENTAGE` (default `0.8`). |
| Recipients | The key owner's `user_email` (from `LiteLLM_UserTable` through the key's `user_id`) is **always added**. Extra addresses come from the threshold map. |
| De-duplication | One email per key per threshold per **`EMAIL_BUDGET_ALERT_TTL`** (default 24 h), tracked in LiteLLM's internal DualCache (in-memory, plus Redis when configured). |
| Delivery | `smtp_email`, `resend_email`, or `sendgrid_email` callback. Amazon SES works through `smtp_email`. |
| Licensing | Key-level budget emails run in the OSS build. Team budget thresholds and team-member alerts need Enterprise, and so does custom branding (`EMAIL_LOGO_URL`, `EMAIL_SIGNATURE`, `EMAIL_SUPPORT_CONTACT`); without a license these values are silently ignored (`base_email.py:777-809`). |

### A.2 Step-by-step setup

#### Step 1: Prepare Amazon SES for SMTP

1. In SES, **verify the sending domain** (e.g. `alerts.<your-domain>`) with DKIM, SPF and DMARC.
2. **Request production access**. Otherwise SES only delivers to verified addresses (sandbox).
3. Go to **SES → SMTP settings → Create SMTP credentials**. This creates an IAM user with `ses:SendRawEmail`, and you get an SMTP username and password. These are *not* the IAM access keys.
4. Store the credentials in **Secrets Manager**, e.g. `litellm/smtp`.
5. Note the endpoint: `email-smtp.<region>.amazonaws.com`, port `587` (STARTTLS).
6. If LiteLLM runs in a private subnet, allow outbound 587 through a NAT gateway, or add an `email-smtp` VPC interface endpoint.

#### Step 2: Set environment variables on the LiteLLM proxy

Inject these through ECS task secrets, a Kubernetes Secret, or similar. Don't put them in `config.yaml`.

```bash
# --- SMTP (Amazon SES) ---
SMTP_HOST="email-smtp.<region>.amazonaws.com"
SMTP_PORT="587"
SMTP_TLS="True"
SMTP_USERNAME="<ses-smtp-username>"
SMTP_PASSWORD="<ses-smtp-password>"
SMTP_SENDER_EMAIL="llm-budget-alerts@alerts.<your-domain>"

# --- Alert behavior ---
# Suppression window per key per threshold. Set it to at least your budget_duration,
# or the 50% email repeats every 24 h while the key stays above 50%.
EMAIL_BUDGET_ALERT_TTL="2592000"          # 30 days, for budget_duration=30d

# Only needed for Option 2 below (single global threshold)
# EMAIL_BUDGET_ALERT_MAX_SPEND_ALERT_PERCENTAGE="0.5"

# --- Email content ---
PROXY_BASE_URL="https://litellm.<your-domain>"
EMAIL_INCLUDE_API_KEY="false"             # never include key material in emails
```

#### Step 3: Turn on email alerting in `config.yaml`

```yaml
litellm_settings:
  callbacks: ["smtp_email"]          # registers SMTPEmailLogger

  # OPTIONAL: thresholds applied to EVERY key that has a max_budget.
  # An empty list means "owner only" (the owner's email is always added).
  # Merged additively with per-key metadata (see Step 5).
  default_key_max_budget_alert_emails:
    "50": []
    # "80": []
    # "100": ["llm-platform@<your-domain>"]

general_settings:
  alerting: ["email"]                # add "slack" too if you also want Slack alerts
  alert_types: ["budget_alerts"]     # omit to keep all alert types

# Strongly recommended with more than one proxy replica: shared dedup cache
# (otherwise each replica can send its own copy of the email)
# litellm_settings:
#   cache: true
#   cache_params:
#     type: redis
#     host: os.environ/REDIS_HOST
#     port: os.environ/REDIS_PORT
#     password: os.environ/REDIS_PASSWORD
```

> Check after deploying: run 2+ replicas, trigger a test alert, and confirm that only **one** email arrives. If duplicates arrive, the dedup cache isn't shared across replicas in your version or config.

#### Step 4: Make sure every key has an owner with an email

The owner email comes from the key's `user_id` → `LiteLLM_UserTable.user_email`. If a key has no `user_id`, or the user has no email, only the extra addresses in the threshold map receive the alert. If the map has none, nothing is sent: the alert is skipped with a log warning.

```bash
# Create (or update) the user with an email
curl -X POST "$LITELLM_URL/user/new" \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H "Content-Type: application/json" \
  -d '{"user_id": "jdoe", "user_email": "jdoe@<your-domain>"}'
```

#### Step 5: Configure the 50% threshold. Pick one option.

**Option 1: per-key thresholds (recommended; flexible recipients and multiple levels)**

```bash
curl -X POST "$LITELLM_URL/key/generate" \
  -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H "Content-Type: application/json" \
  -d '{
    "user_id": "jdoe",
    "key_alias": "jdoe-dev",
    "max_budget": 100,
    "budget_duration": "30d",
    "metadata": {
      "max_budget_alert_emails": {
        "50":  [],
        "80":  ["team-lead@<your-domain>"],
        "100": ["team-lead@<your-domain>", "llm-platform@<your-domain>"]
      }
    }
  }'
```

For existing keys, use `POST /key/update` with `{"key": "<sk-... or key hash>", "metadata": {...}}`. Send the **full** metadata object, because depending on version `/key/update` may replace metadata instead of merging it. Read the current value with `/key/info` first.

If you set `default_key_max_budget_alert_emails` in Step 3, you can skip per-key metadata entirely: every key with a `max_budget` gets the 50% owner alert.

**Option 2: one global percentage (simplest, owner only)**

Set `EMAIL_BUDGET_ALERT_MAX_SPEND_ALERT_PERCENTAGE="0.5"` and do **not** set `default_key_max_budget_alert_emails`. This applies to keys **without** `max_budget_alert_emails`. It emails only the owner, and only while `spend < max_budget` (`auth_checks.py:7317-7321`).

**Option 3: soft budget**

Set `soft_budget` = 50% of `max_budget` on each key. LiteLLM sends a "Soft Budget Crossed" email. This works, but you have to keep two numbers in sync per key, so Option 1 or 2 is cleaner.

#### Step 6: Test end to end

1. Create a test user with your own email, and a key with `max_budget: 0.02`, `budget_duration: "1d"`, and `metadata.max_budget_alert_emails: {"50": []}`.
2. Send a few cheap requests with that key until `GET /key/info` shows `spend ≥ 0.01`.
3. Send **one more request**. The check runs at auth time on the next request.
4. Check the proxy logs (start with `--detailed_debug`) for `send_max_budget_alert_email_event`, then check your inbox and the SES sending statistics.
5. Send another request and confirm that **no second email** arrives (dedup).

### A.3 Limitations of the native approach

| Limitation | Impact | Mitigation |
|---|---|---|
| Fires only when the key is used | A key that crosses 50% on its last request of the day alerts on its *next* request | Usually acceptable: no usage means no new spend |
| Dedup is TTL-based, not tied to the budget period | Repeat emails after the TTL. If the TTL outlives a budget reset, the next period's 50% alert can be suppressed | Set `EMAIL_BUDGET_ALERT_TTL` ≈ `budget_duration`. With mixed durations per key, use Part B |
| Dedup state is in a cache | A Redis flush or restart (without Redis) can resend an alert. Multiple replicas without shared Redis can send duplicates | Configure Redis |
| No audit trail | No record of who was emailed and when | Use proxy logs, or Part B |
| Template and branding | Custom logo, signature and support contact require Enterprise | Use Part B for full control |
| Email send failure | Logged, and the claim is released, so the next request retries. No DLQ | Use Part B for durable delivery |

---

## Part B: RDS trigger as an alternative ("RDS callback")

LiteLLM stores spend in its PostgreSQL database (`public."LiteLLM_VerificationToken".spend`). On **Amazon RDS for PostgreSQL** (12.6+, 13.2+, 14.1+, 15–18) and **Aurora PostgreSQL**, the `aws_lambda` extension lets the database invoke a Lambda function. A trigger on the spend column can therefore detect the 50% crossing and hand it to Lambda → SES.

> **RDS Event Notifications are not suitable for this.** They cover instance events (failover, backup, and so on), not row changes. The mechanism here is a PostgreSQL trigger plus `aws_lambda.invoke`.

### B.1 Recommended design: transactional outbox

```mermaid
flowchart LR
    LL["LiteLLM proxy<br/>batch spend writes (~10 s)"] -->|UPDATE spend| T[("RDS PostgreSQL<br/>LiteLLM_VerificationToken")]
    T -->|AFTER UPDATE trigger<br/>crossing ≥ 50%| O[("budget_alerts.outbox<br/>UNIQUE(token, pct, period)")]
    C["pg_cron<br/>every 30 s"] -->|dispatch pending rows| O
    C -->|aws_lambda.invoke<br/>'Event' (async)| L["λ budget-alert-mailer"]
    L -->|SendEmail| SES["Amazon SES"] --> U["Key owner"]
    L -.->|on-failure destination| DLQ["SQS DLQ"]
```

**Why use an outbox instead of calling Lambda directly from the trigger?**

- The trigger runs **inside LiteLLM's spend-write transaction**. A direct `aws_lambda.invoke` there adds a network round-trip to every batch write. If Lambda is unreachable, it would also **fail LiteLLM's spend update**.
- Direct invocation isn't transactional: if LiteLLM's transaction rolls back, the Lambda has already fired.
- The outbox insert is cheap, local, and commits atomically with the spend change. A `UNIQUE` constraint gives **exactly one alert per key, per threshold, per budget period**. That is stronger dedup than Part A and is the same guarantee the `alert-state` DynamoDB table provides in the poller design.

### B.2 Step-by-step setup

#### Step 1: Network path from RDS to Lambda

- **Private RDS (typical):** create a **Lambda VPC interface endpoint** in the RDS VPC. Then, in a **custom DB parameter group**, set `rds.custom_dns_resolution = 1`, attach the group, and **reboot**. Alternatively, route outbound 443 through a NAT gateway.
- **Public RDS:** add a security-group egress rule for TCP 443.
- Kerberos-authenticated instances can have DNS conflicts with Lambda endpoints (see the AWS docs).

#### Step 2: IAM role that lets RDS invoke the function

```bash
aws iam create-policy --policy-name rds-invoke-budget-mailer --policy-document '{
  "Version": "2012-10-17",
  "Statement": [{ "Effect": "Allow", "Action": "lambda:InvokeFunction",
    "Resource": "arn:aws:lambda:<region>:<acct>:function:budget-alert-mailer" }]
}'

aws iam create-role --role-name rds-lambda-budget-alerts --assume-role-policy-document '{
  "Version": "2012-10-17",
  "Statement": [{ "Effect": "Allow", "Principal": { "Service": "rds.amazonaws.com" },
    "Action": "sts:AssumeRole" }]
}'

aws iam attach-role-policy --role-name rds-lambda-budget-alerts \
  --policy-arn arn:aws:iam::<acct>:policy/rds-invoke-budget-mailer

aws rds add-role-to-db-instance --db-instance-identifier <litellm-db> \
  --feature-name Lambda --role-arn arn:aws:iam::<acct>:role/rds-lambda-budget-alerts
# Aurora: use add-role-to-db-cluster
```

#### Step 3: Enable pg_cron (for the dispatcher)

In the same custom parameter group:

- `shared_preload_libraries` → add `pg_cron`
- `cron.database_name` → the LiteLLM database name (or leave it as `postgres` and use `cron.schedule_in_database`)

Reboot the instance.

#### Step 4: Install extensions and create the outbox (as `rds_superuser`)

Keep all custom objects in a **separate schema** so LiteLLM's Prisma migrations (and especially `--use_prisma_db_push`) never see or drop them.

```sql
CREATE EXTENSION IF NOT EXISTS aws_lambda CASCADE;   -- also installs aws_commons
CREATE EXTENSION IF NOT EXISTS pg_cron;

CREATE SCHEMA IF NOT EXISTS budget_alerts;

CREATE TABLE budget_alerts.outbox (
  id              bigserial PRIMARY KEY,
  token           text        NOT NULL,          -- hashed key (LiteLLM stores hashes, not sk-...)
  key_alias       text,
  user_id         text,
  user_email      text,
  threshold_pct   int         NOT NULL,
  spend           double precision NOT NULL,
  max_budget      double precision NOT NULL,
  period_key      text        NOT NULL,          -- budget_reset_at, or 'none'
  created_at      timestamptz NOT NULL DEFAULT now(),
  dispatched_at   timestamptz,
  attempts        int         NOT NULL DEFAULT 0,
  last_error      text,
  CONSTRAINT outbox_once_per_period UNIQUE (token, threshold_pct, period_key)
);

CREATE INDEX outbox_pending ON budget_alerts.outbox (id) WHERE dispatched_at IS NULL;
```

#### Step 5: Trigger that detects the crossing

```sql
CREATE OR REPLACE FUNCTION budget_alerts.on_key_spend_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = budget_alerts, public
AS $$
DECLARE
  pct     int;
  v_email text;
BEGIN
  IF NEW.max_budget IS NULL OR NEW.max_budget <= 0 THEN
    RETURN NEW;
  END IF;

  FOREACH pct IN ARRAY ARRAY[50] LOOP            -- e.g. ARRAY[50, 80, 100]
    IF NEW.spend >= NEW.max_budget * pct / 100.0
       AND (COALESCE(OLD.spend, 0) < NEW.max_budget * pct / 100.0
            OR OLD.max_budget IS DISTINCT FROM NEW.max_budget)
    THEN
      SELECT u.user_email INTO v_email
      FROM public."LiteLLM_UserTable" u
      WHERE u.user_id = NEW.user_id;

      INSERT INTO budget_alerts.outbox
        (token, key_alias, user_id, user_email, threshold_pct, spend, max_budget, period_key)
      VALUES
        (NEW.token, NEW.key_alias, NEW.user_id, v_email, pct, NEW.spend, NEW.max_budget,
         COALESCE(NEW.budget_reset_at::text, 'none'))
      ON CONFLICT ON CONSTRAINT outbox_once_per_period DO NOTHING;
    END IF;
  END LOOP;

  RETURN NEW;
EXCEPTION WHEN OTHERS THEN
  -- Never break LiteLLM's spend write because of alerting.
  RAISE WARNING 'budget_alerts trigger failed for token %: %', NEW.token, SQLERRM;
  RETURN NEW;
END;
$$;

CREATE TRIGGER key_spend_budget_alert
AFTER UPDATE OF spend, max_budget ON public."LiteLLM_VerificationToken"
FOR EACH ROW
WHEN (NEW.spend IS DISTINCT FROM OLD.spend OR NEW.max_budget IS DISTINCT FROM OLD.max_budget)
EXECUTE FUNCTION budget_alerts.on_key_spend_change();
```

How budget periods reset: LiteLLM's reset job sets `spend = 0` and moves `budget_reset_at` forward (`reset_budget_job.py`). The next 50% crossing therefore has a new `period_key`, and a new alert is inserted. You need no cleanup logic.

#### Step 6: Dispatcher, from outbox to Lambda (asynchronous)

```sql
CREATE OR REPLACE FUNCTION budget_alerts.dispatch(batch_size int DEFAULT 100)
RETURNS int
LANGUAGE plpgsql
AS $$
DECLARE
  r     budget_alerts.outbox%ROWTYPE;
  sent  int := 0;
  fn    aws_commons._lambda_function_arn_1 :=
          aws_commons.create_lambda_function_arn(
            'arn:aws:lambda:<region>:<acct>:function:budget-alert-mailer');
BEGIN
  FOR r IN
    SELECT * FROM budget_alerts.outbox
    WHERE dispatched_at IS NULL AND attempts < 10
    ORDER BY id
    LIMIT batch_size
    FOR UPDATE SKIP LOCKED
  LOOP
    BEGIN
      PERFORM aws_lambda.invoke(fn, row_to_json(r)::json, 'Event');   -- async, returns 202
      UPDATE budget_alerts.outbox SET dispatched_at = now() WHERE id = r.id;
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

-- pg_cron 1.5+ supports second intervals; use '* * * * *' (every minute) on older versions
SELECT cron.schedule_in_database(
  'budget-alert-dispatch', '30 seconds',
  $$SELECT budget_alerts.dispatch()$$,
  '<litellm_db_name>');
```

Once the `Event` invoke returns 202, Lambda owns delivery: it retries twice automatically, then sends the event to the on-failure destination.

#### Step 7: The mailer Lambda (TypeScript, no DB access needed)

The payload already contains the recipient, so the function needs only SES permissions. It needs no database credentials and no LiteLLM admin key.

```ts
// budget-alert-mailer/index.ts — Node.js 22.x
import { SESv2Client, SendEmailCommand } from "@aws-sdk/client-sesv2";

const ses = new SESv2Client({});
const FROM = process.env.SENDER_EMAIL!;
const CC = (process.env.CC_EMAILS ?? "").split(",").filter(Boolean);

interface OutboxRow {
  id: number;
  key_alias: string | null;
  user_email: string | null;
  threshold_pct: number;
  spend: number;
  max_budget: number;
}

export const handler = async (row: OutboxRow): Promise<void> => {
  const to = row.user_email ? [row.user_email] : CC;
  if (to.length === 0) {
    console.warn(JSON.stringify({ msg: "no recipient", outboxId: row.id }));
    return;
  }
  const key = row.key_alias ?? "your LiteLLM key";
  await ses.send(new SendEmailCommand({
    FromEmailAddress: FROM,
    Destination: { ToAddresses: to, CcAddresses: row.user_email ? CC : [] },
    ConfigurationSetName: process.env.SES_CONFIGURATION_SET,
    Content: { Simple: {
      Subject: { Data: `${key} has used ${row.threshold_pct}% of its budget` },
      Body: { Text: { Data:
        `${key} has spent $${row.spend.toFixed(2)} of its $${row.max_budget.toFixed(2)} budget ` +
        `(${row.threshold_pct}%). Requests are blocked once the budget is exhausted.` } },
    } },
  }));
  console.log(JSON.stringify({ msg: "alert sent", outboxId: row.id, pct: row.threshold_pct }));
};
// Throwing (e.g. SES error) makes Lambda async retry, then the on-failure destination.
```

Lambda configuration:

- Execution role: `ses:SendEmail` limited to the SES identity and `ses:FromAddress`, plus `AWSLambdaBasicExecutionRole`.
- Async invocation config: max retry attempts 2, max event age 1 h, **on-failure destination = SQS DLQ**.
- No VPC attachment needed, because it calls only SES.

#### Step 8: Grant privileges and test

```sql
-- If a non-superuser owns the cron job / dispatcher:
GRANT USAGE ON SCHEMA aws_lambda TO <alert_owner>;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA aws_lambda TO <alert_owner>;
```

Test on a **dedicated test key** only:

```sql
-- 1. Smoke-test Lambda reachability
SELECT * FROM aws_lambda.invoke(
  aws_commons.create_lambda_function_arn('arn:aws:lambda:<region>:<acct>:function:budget-alert-mailer'),
  '{"id":0,"key_alias":"smoke-test","user_email":"you@<your-domain>","threshold_pct":50,"spend":1,"max_budget":2}'::json,
  'Event');

-- 2. Simulate the crossing (test key only!)
UPDATE public."LiteLLM_VerificationToken"
SET spend = max_budget * 0.51
WHERE key_alias = 'budget-alert-test';

SELECT * FROM budget_alerts.outbox ORDER BY id DESC LIMIT 5;   -- 1 row, dispatched_at NULL
SELECT budget_alerts.dispatch();                                 -- returns 1, email arrives

-- 3. Repeat the UPDATE with a higher spend: no new outbox row (dedup)
```

Also test with real traffic: make requests with the test key until it crosses 50%, and confirm the row appears within about `PROXY_BATCH_WRITE_AT` seconds.

#### Step 9: Operate it

- **Backlog alarm:** alert if `SELECT count(*) FROM budget_alerts.outbox WHERE dispatched_at IS NULL AND created_at < now() - interval '5 min'` is greater than 0. Run it as a CloudWatch Synthetics canary or a small scheduled check.
- **Poison rows:** rows with `attempts >= 10` stop retrying. Alarm on them and inspect `last_error`.
- **Lambda:** alarms on `Errors`, and on DLQ depth > 0.
- **pg_cron health:** check `SELECT * FROM cron.job_run_details ORDER BY start_time DESC LIMIT 20;`.
- **Retention:** run a daily `cron.schedule` job that deletes dispatched rows older than 90 days.
- **Upgrades:** after every LiteLLM upgrade, confirm the trigger still exists (`\d+ "LiteLLM_VerificationToken"`). A migration that drops and recreates the table would remove it. Keep the SQL in your IaC or migration repo and re-apply it idempotently.

### B.3 Caveats of the RDS approach

| Caveat | Detail |
|---|---|
| Coupled to LiteLLM's internal schema | Table and column names (`LiteLLM_VerificationToken.spend`, `max_budget`, `budget_reset_at`, `LiteLLM_UserTable.user_email`) aren't a public API and can change between versions. Pin the version and re-test on upgrade. |
| Keys whose budget lives in `LiteLLM_BudgetTable` | If a key's limit comes from a linked `budget_id` instead of `max_budget` on the key row, the trigger above won't see it. Extend it to join `LiteLLM_BudgetTable` if you use that pattern. |
| Team, user and org budgets | Only key spend is covered. Add similar triggers on `LiteLLM_TeamTable` or `LiteLLM_UserTable` if needed. |
| Write-path overhead | One extra row-trigger evaluation per key per batch flush. It's negligible, and the outbox insert happens only on crossings. |
| Managed RDS only | Needs RDS or Aurora PostgreSQL with `aws_lambda` and `pg_cron`. It doesn't work if LiteLLM uses a different DB host. |
| DB change ownership | You need `rds_superuser` and a parameter-group change with a **reboot**. Coordinate with whoever owns the LiteLLM database. |

---

## Part C: Comparison and recommendation

| | **A. LiteLLM native** | **B. RDS trigger + outbox** | **Existing design: EventBridge poller** ([doc](budget-alert-architecture.md)) |
|---|---|---|---|
| New infrastructure | None (SES SMTP credentials) | Lambda, IAM role, pg_cron, VPC endpoint, DB reboot | EventBridge, Lambda, 2× DynamoDB, Secrets Manager |
| Latency to alert | Next request after crossing | ~10 s flush + ≤30 s dispatch | Up to the schedule interval (5–15 min) |
| Dedup guarantee | Cache TTL (≈ once per TTL) | **Once per key / threshold / budget period** (DB constraint) | Once per period (DynamoDB conditional write) |
| Survives restarts / multi-replica | Needs Redis | Yes | Yes |
| Audit trail | Logs only | `outbox` table | `alert-state` table |
| Email template control | Fixed. Branding needs Enterprise | Full | Full |
| Coupling | LiteLLM public config | **LiteLLM internal DB schema** | LiteLLM public API (`/key/info`) |
| Privileged credential needed | No | No (RDS role invokes Lambda) | Yes (LiteLLM admin key) |
| Scales with key count | Free | Free (event-driven) | O(keys) API calls per run |
| Effort | Hours | 2–4 days | 3–5 days |

**Recommendation**

1. **Start with Part A** if you're on a recent LiteLLM release. Use `default_key_max_budget_alert_emails: {"50": []}`, set `EMAIL_BUDGET_ALERT_TTL` to match `budget_duration`, and configure Redis if you run more than one replica. It covers the "email at 50%" requirement with configuration only.
2. **Move to Part B** if you need guaranteed once-per-period delivery, an audit trail, custom templates without an Enterprise license, or alerts that don't depend on proxy-side cache state. Of the out-of-band options it has the lowest latency, and it avoids the poller's privileged-key requirement and O(keys) API calls. The trade-off is coupling to LiteLLM's internal schema.
3. Prefer the **poller** design only if you can't modify the LiteLLM database (no `rds_superuser`, a DB owned by another team, or a non-RDS host). It's the only option that uses nothing but LiteLLM's public API.

### Open questions

1. Which LiteLLM version is deployed? (It decides whether `max_budget_alert_emails` and `default_key_max_budget_alert_emails` are available.)
2. How many proxy replicas run, and is Redis already configured?
3. Is the LiteLLM DB on RDS or Aurora PostgreSQL, and who owns parameter-group changes and reboots?
4. Do all keys have a `user_id` whose user has a `user_email`?
5. Do any keys get their budget from `budget_id` (`LiteLLM_BudgetTable`) instead of `max_budget`?
