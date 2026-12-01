# rds-budget-alert

Alerts a LiteLLM virtual-key owner when the key's spend reaches **50%, 75% and 90% of its `max_budget`** (configurable). The trigger runs inside the LiteLLM RDS PostgreSQL database, and the email is sent by a Lambda function that the database invokes.

> **Current status: log-only.** The Lambda renders the alert email and writes it to CloudWatch Logs; it does not call SES yet. To switch to real email, see [`docs/LAB.md` Part 3](docs/LAB.md#part-3-next-step-send-real-email-with-ses).

**Start here:** [`docs/BLUEPRINT.md`](docs/BLUEPRINT.md) (big picture + summarized steps). **Hands-on lab:** [`docs/LAB.md`](docs/LAB.md). Architecture (AWS diagram, flow, failure modes): [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md). Design rationale: [`../litellm-50pct-budget-email-alerts.md`](../litellm-50pct-budget-email-alerts.md), Part B.

![Architecture](docs/architecture.png)

```
LiteLLM proxy ──UPDATE spend──▶ "LiteLLM_VerificationToken"
                                     │ AFTER UPDATE trigger (crossed 50/75/90%?)
                                     ▼
                          budget_alerts.outbox   UNIQUE(key, pct, budget period)
                                     │ pg_cron, every 30 s: budget_alerts.dispatch()
                                     ▼
                   aws_lambda.invoke(..., 'Event')  ──▶  λ budget-alert-mailer ──▶ CloudWatch Logs (SES later)
                                                              └─ failures ─▶ SQS DLQ
```

- **The trigger only writes a row.** No AWS call happens inside LiteLLM's spend transaction, and any trigger error is downgraded to a `WARNING`, so LiteLLM's writes can never fail because of alerting.
- **One email per key, per threshold, per budget period.** When LiteLLM resets a budget, it sets `spend = 0` and moves `budget_reset_at` forward, which starts a new period.
- **The Lambda has no DB credentials and no LiteLLM admin key.** The payload already carries the owner's email, looked up from `LiteLLM_UserTable`.

## Layout

| Path | What |
|---|---|
| `docs/` | Blueprint, hands-on lab, architecture doc, and AWS diagram (`architecture.drawio` is editable; `architecture.png` is the render) |
| `sql/000_extensions.sql` | `aws_lambda` extension (RDS only) |
| `sql/001_outbox_and_trigger.sql` | `budget_alerts` schema, settings, outbox, and the trigger on `LiteLLM_VerificationToken` |
| `sql/002_dispatcher.sql` | `budget_alerts.dispatch()`: sends pending rows to Lambda asynchronously |
| `sql/003_schedule.sql` | pg_cron jobs: dispatch every 30 s, plus daily cleanup |
| `lambda/` | TypeScript mailer (log-only for now) and unit tests |
| `infra/` | Terraform: Lambda, DLQ, alarms, RDS→Lambda IAM role, optional Lambda VPC endpoint |
| `scripts/apply-sql.sh` | Applies `sql/` to RDS (idempotent) |
| `scripts/destroy-lab.sh` | Deletes the lab's hand-made AWS resources (RDS instance, parameter/subnet groups, VPC) |
| `test/sql/` | Local PostgreSQL test with stubbed `aws_lambda` |

## Prerequisites

- LiteLLM using **RDS for PostgreSQL** 12.6+, 13.2+, 14.1+, or 15–18. Aurora PostgreSQL also works; see the note in `infra/main.tf`.
- Keys carry a `max_budget` and a `user_id` whose user has a `user_email`. Without an email, alerts go to `cc_emails`.
- `rds_superuser` access, and permission to change the DB parameter group and **reboot** the instance.
- Terraform ≥ 1.5, Node.js 22, and `psql`.

## Deploy

### 1. Parameter group (one-time, requires a reboot)

In the instance's **custom** DB parameter group:

| Parameter | Value | Why |
|---|---|---|
| `shared_preload_libraries` | add `pg_cron` | dispatcher schedule |
| `cron.database_name` | `postgres` (default) or the LiteLLM DB | where pg_cron metadata lives |
| `rds.custom_dns_resolution` | `1` | only if the RDS instance is private and reaches Lambda through a VPC endpoint |

Then reboot the instance.

Network: a private instance needs either a NAT gateway or the Lambda VPC endpoint (`create_lambda_vpc_endpoint = true`). A public instance needs only security-group egress on 443.

### 2. Build the Lambda and apply Terraform

```bash
(cd lambda && npm ci && npm test)          # builds lambda/build/src

cd infra
cp terraform.tfvars.example terraform.tfvars   # edit
terraform init
terraform apply
```

### 3. Install the database objects

```bash
export PGHOST=<rds-endpoint> PGUSER=<rds_superuser> PGPASSWORD=...
export LITELLM_DB=litellm
export LAMBDA_ARN=$(terraform -chdir=infra output -raw lambda_arn)
./scripts/apply-sql.sh
```

Re-run this script after every LiteLLM upgrade. It's idempotent and re-creates the trigger if a migration dropped it.

### 4. Smoke test against RDS (use a dedicated test key)

```sql
-- Lambda reachable from RDS? Expect status_code 202, and a log line in /aws/lambda/budget-alert-mailer.
SELECT status_code FROM aws_lambda.invoke(
  aws_commons.create_lambda_function_arn('<lambda_arn>'),
  '{"outbox_id":0,"key_alias":"smoke-test","user_email":"you@example.com","threshold_pct":50,"spend":5,"max_budget":10,"period_key":"none"}'::json,
  'Event');

-- Full path: create a key via LiteLLM with max_budget=0.02 for a user with your email,
-- send requests until spend >= 0.01, then within ~40 s:
SELECT id, key_alias, user_email, spend, max_budget, dispatched_at, attempts, last_error
FROM budget_alerts.outbox ORDER BY id DESC LIMIT 5;
```

## Configuration

```sql
-- Thresholds (percent of max_budget). Default: '{50,75,90}'.
-- Each threshold alerts once per budget period, including when one spend write
-- crosses several (they are sent in order, lowest first).
UPDATE budget_alerts.settings SET thresholds = '{50,75,90}';

-- Give up on a row after N failed dispatch attempts (default 10).
UPDATE budget_alerts.settings SET max_attempts = 20;
```

Lambda environment variable (set via Terraform): `CC_EMAILS` (comma-separated).

## Operate

| Check | Query / signal |
|---|---|
| Backlog | `SELECT count(*) FROM budget_alerts.outbox WHERE dispatched_at IS NULL AND created_at < now() - interval '5 min'` should be 0 |
| Gave up | `SELECT * FROM budget_alerts.outbox WHERE dispatched_at IS NULL AND attempts >= (SELECT max_attempts FROM budget_alerts.settings)` |
| Scheduler | `SELECT * FROM cron.job_run_details ORDER BY start_time DESC LIMIT 20` |
| Lambda failures | CloudWatch alarms `budget-alert-mailer-errors` and `budget-alert-mailer-dlq-not-empty` |
| Resend a row | `UPDATE budget_alerts.outbox SET dispatched_at = NULL, attempts = 0 WHERE id = ...` |

## Test locally

```bash
(cd lambda && npm ci && npm test)
./test/sql/run.sh          # auto-detects a local PostgreSQL server; override with PG_BIN=/path/to/bin
```

`test/sql/run.sh` starts a throwaway PostgreSQL, creates the LiteLLM tables the trigger uses, and replaces `aws_lambda` with a stub that records invocations. It then runs 13 scenarios: default thresholds, crossing, dedup, dispatch, stepping through 75/90, budget reset, no budget, `max_budget` change, Lambda outage and retry, a multi-threshold jump that sends one alert per threshold, custom thresholds, and a trigger failure that must not block the write.

## Limitations

- **Coupled to LiteLLM's internal schema.** The project relies on `LiteLLM_VerificationToken` (`spend`, `max_budget`, `budget_reset_at`, `key_alias`, `user_id`) and `LiteLLM_UserTable.user_email`. Pin the LiteLLM version and re-run the local tests when upgrading.
- **Key budgets only.** Keys whose limit comes from a linked `LiteLLM_BudgetTable` row (via `budget_id`) aren't covered, and neither are team, user, or org budgets.
- **Alert latency.** About 10 s for LiteLLM's batch spend flush, plus up to 30 s of dispatch interval.
- **At-least-once from the Lambda side.** Once SES is wired in, a duplicate email is possible if SES accepts the send but the Lambda then fails before returning. This is rare.
