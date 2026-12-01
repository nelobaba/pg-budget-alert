# Blueprint: LiteLLM Budget Alerts via RDS Callback

A one-page overview of what we're building, the order it's built in, and why each piece exists.

For the detail behind each part:
- [`LAB.md`](LAB.md): hands-on, command by command
- [`ARCHITECTURE.md`](ARCHITECTURE.md): components, failure modes, security
- [`../README.md`](../README.md): deploy and operate

---

## 1. The big picture

**Problem.** LiteLLM virtual keys have a `max_budget`. When a key runs out, its requests are rejected, and nobody hears about it before that happens.

**Goal.** Warn the key owner as spend approaches the limit:
- at **50%, 75% and 90%** of `max_budget`
- **one alert per threshold per budget period**
- with no changes to LiteLLM itself

**Idea.** LiteLLM already writes every key's spend to its PostgreSQL database on Amazon RDS. So let the database notice the crossing, and let the database call AWS Lambda to send the alert.

![Architecture](architecture.png)

```
 App ──▶ LiteLLM ──UPDATE spend──▶ RDS PostgreSQL
                                     │
                                     │ ① trigger: crossed 50/75/90%?  → INSERT outbox row
                                     │ ② pg_cron every 30 s           → dispatch pending rows
                                     │ ③ aws_lambda.invoke('Event')   ─────────────┐
                                     ▼                                             ▼
                           budget_alerts.outbox                         λ budget-alert-mailer
                       (one row per key/threshold/period)          logs the email today; SES later
                                                                     failures → retries → SQS DLQ
```

**Three ideas carry the design:**

| Idea | What it means | Why |
|---|---|---|
| **Detect in the database** | A row trigger on LiteLLM's key table compares spend to the thresholds on every spend write | No polling and no LiteLLM changes. The alert is created the moment spend is recorded |
| **Transactional outbox** | The trigger only *writes a row*. A separate job sends it | AWS calls never run inside LiteLLM's write transaction, so alerting can't slow or break billing |
| **Dedup by constraint** | `UNIQUE (key, threshold, budget period)` on the outbox | Each alert is sent once per period without a cache. A budget reset starts a new period automatically |

**Current state:**
- The thresholds are `{50,75,90}`, set in `budget_alerts.settings`.
- One write that crosses several thresholds produces one alert for each, sent lowest first.
- The Lambda **logs** the email to CloudWatch. It doesn't send through SES yet (see step 13).

---

## 2. How an alert flows

In one sentence:

> When a spend write **crosses** a threshold, the trigger **inserts an outbox row in the same transaction**. Every 30 s, a pg_cron job runs `dispatch()`, which picks up **pending** rows and invokes the Lambda **asynchronously**, once per row. The Lambda builds the email for the key owner (plus any CC addresses). **Today it only logs that email to CloudWatch**; SES delivery comes in step 13.

Four details make that sentence precise:

| Detail | What it means |
|---|---|
| **"Crosses", not "exceeds"** | The trigger fires on the one write where spend moves from below a threshold to at or above it. Later writes while spend stays above do nothing, and the `UNIQUE` constraint blocks a second row for the same threshold in the same budget period. A budget reset starts a new period, so all thresholds can fire again |
| **A row, written atomically** | The outbox row commits together with LiteLLM's spend update. If that transaction rolls back, the row disappears too, so no alert is lost or invented |
| **Only pending rows are dispatched** | `dispatch()` takes up to 100 rows where `dispatched_at IS NULL`. It marks a row dispatched as soon as Lambda **accepts** the event (HTTP 202), without waiting for the email |
| **The Lambda never reads the database** | Everything it needs, including the owner's email, is in the payload |

### Failure handling: where SQS and CloudWatch come in

Neither SQS nor CloudWatch is on the normal path. They exist for when something goes wrong. Failures can happen in two places, and each is caught by something different:

| Where it fails | Example | What catches it |
|---|---|---|
| **① Before Lambda accepts the event** (RDS → Lambda) | No network route, IAM denied, Lambda throttled | **The outbox.** The row stays pending with `attempts` and `last_error`, and is retried every 30 s, up to `max_attempts` (10). SQS never sees it |
| **② After Lambda accepts it** (inside the function) | Malformed payload; once SES is added, SES throttling or rejection | **Lambda's async retries, then SQS.** Lambda retries 2×. If it still fails, or the event is more than 1 h old, Lambda puts the event and its error in `budget-alert-mailer-dlq` |

**SQS (the dead-letter queue):** holds alerts that failed *inside* the Lambda for 14 days, for someone to inspect and replay. Nothing reads from it automatically. With today's log-only Lambda, almost the only failure is a malformed payload, so the DLQ matters mainly once SES is added.

**CloudWatch** has three jobs:

| Role | Resource | What it does |
|---|---|---|
| **Logs** | Log group `/aws/lambda/budget-alert-mailer` | Collects every `console.log` from the Lambda. Today that log line *is* the "email" |
| **Lambda error alarm** | `budget-alert-mailer-errors` | Fires when the function's `Errors` metric is above 0 |
| **DLQ alarm** | `budget-alert-mailer-dlq-not-empty` | Fires when any message is sitting in the DLQ |

**Two gaps to know about:**
- **Alarms notify no one unless they have an SNS topic.** The topic comes from the Terraform variable `alarm_sns_topic_arn`. The lab doesn't set it, so in the sandbox the alarms only change state in the console. Point it at an SNS topic with an email subscription to get notified.
- **CloudWatch can't see failure ①.** If RDS can't reach Lambda, rows pile up in the outbox, but no alarm fires, because Lambda was never invoked. Watch that backlog with the queries in step 12, or with `cron.job_run_details`. Trigger `WARNING`s go to the PostgreSQL log, which reaches CloudWatch only if RDS log export is enabled. A possible improvement: have `dispatch()` publish a pending-rows metric with an alarm on it.

```
spend crosses 75% ──▶ trigger INSERTs outbox row (same transaction as LiteLLM's write)
                          │
            every 30 s    ▼
            pg_cron ─▶ dispatch() ─▶ aws_lambda.invoke('Event')
                          │                │
     ① invoke fails ◀─────┘                └──▶ 202 accepted → row marked dispatched
       (network / IAM)                              │
       row stays pending,                           ▼
       retried next run                    Lambda runs ─▶ logs email ─▶ CloudWatch Logs
       (no CloudWatch alarm)                        │
                                     ② throws? retry ×2 ─▶ still failing ─▶ SQS DLQ
                                                │                              │
                                         Errors alarm                   DLQ-depth alarm
                                                └──────────▶ SNS (if configured) ◀──┘
```

---

## 3. Build steps at a glance

| # | Step | Layer | Done by |
|---|---|---|---|
| 1 | Network path from RDS to Lambda | Network | AWS CLI / Terraform |
| 2 | DB parameter group (pg_cron) | RDS | AWS CLI |
| 3 | Mailer Lambda, DLQ and alarms | AWS | Terraform (`infra/`) |
| 4 | IAM role that lets RDS invoke Lambda | AWS | Terraform (`infra/`) |
| 5 | `aws_lambda` extension | Database | `sql/000_extensions.sql` |
| 6 | `budget_alerts` schema and settings | Database | `sql/001_outbox_and_trigger.sql` |
| 7 | Outbox table | Database | `sql/001_outbox_and_trigger.sql` |
| 8 | Spend trigger | Database | `sql/001_outbox_and_trigger.sql` |
| 9 | Dispatcher function | Database | `sql/002_dispatcher.sql` |
| 10 | pg_cron schedule | Database | `sql/003_schedule.sql` |
| 11 | Verify end to end | All | psql + CloudWatch Logs |
| 12 | Operate and upgrade | All | Alarms, queries, `scripts/apply-sql.sh` |
| 13 | Go live with SES email | AWS | Lambda + IAM change |

Steps 5–10 are applied in one go by `scripts/apply-sql.sh`. Steps 3–4 come from one `terraform apply`.

---

## 4. Each step: what it does and why

### Step 1: Network path from RDS to Lambda

**What:** gives the database a route to the Lambda API on HTTPS port 443. There are three ways:
- **Private RDS:** add a Lambda VPC interface endpoint (optional in `infra/`), or route through a NAT gateway.
- **Lab:** a dedicated VPC with public subnets and an internet gateway. The RDS security group admits only your IP on 5432.
- **Public RDS:** security-group egress on 443.

**Why:** `aws_lambda.invoke()` is an HTTPS call to the Lambda service, made by the database itself. With no route, every dispatch fails with "could not connect". Control Tower accounts usually have no default VPC and only private subnets, so the lab builds its own VPC.

### Step 2: DB parameter group with pg_cron

**What:** a custom parameter group that adds `pg_cron` to `shared_preload_libraries`, applied with a **reboot**. If a private instance reaches Lambda through the VPC endpoint, also set `rds.custom_dns_resolution = 1`.

**Why:** pg_cron runs the dispatcher on a schedule inside the database. It can only be loaded at server start. Without the DNS parameter, RDS can't resolve the VPC endpoint's private DNS name.

### Step 3: Mailer Lambda, dead-letter queue and alarms

**What:** deploys `budget-alert-mailer` (Node.js 22). It validates the payload, picks the recipients (the owner, plus `CC_EMAILS`), renders the email and **logs it**. The function also gets:
- an async-invoke config: 2 retries, a maximum event age of 1 h, then an SQS dead-letter queue (kept for 14 days)
- CloudWatch Logs, plus alarms on Lambda `Errors` and on DLQ depth. The alarms notify SNS only if `alarm_sns_topic_arn` is set

**Why:**
- Rendering and delivering the email is the only work that needs AWS APIs. Keeping it in Lambda keeps the database side pure SQL.
- The payload already carries the owner's email, so the Lambda needs no database credentials and no LiteLLM admin key.
- The DLQ and alarms make sure an alert that fails *inside* the Lambda is noticed rather than lost. Failures *before* Lambda accepts the event are handled by the outbox instead (see section 2).

### Step 4: IAM role that lets RDS invoke Lambda

**What:** creates a role that `rds.amazonaws.com` can assume. Its only permission is `lambda:InvokeFunction` on the mailer. The role is associated with the DB instance under feature name **`Lambda`**.

**Why:** the database calls Lambda as itself, not as a user, so it needs its own identity. Scoping it to one function means a compromised database can invoke this mailer and nothing else.

### Step 5: Install the `aws_lambda` extension

**What:** `CREATE EXTENSION aws_lambda CASCADE`, which also installs `aws_commons`.

**Why:** this provides `aws_lambda.invoke()`, the "RDS callback" itself, using the role from step 4 and the network path from step 1. It's available on RDS and Aurora PostgreSQL 12.6+.

### Step 6: `budget_alerts` schema and settings

**What:** a separate schema with a one-row `settings` table:

| Setting | Default | Meaning |
|---|---|---|
| `thresholds` | `{50,75,90}` | Alert levels, as % of `max_budget` |
| `lambda_arn` | set by step 9 | Which function to invoke |
| `max_attempts` | 10 | Dispatch attempts before a row is parked |

**Why:**
- LiteLLM's Prisma migrations manage the `public` schema, so our objects live elsewhere and are never altered or dropped by an upgrade.
- Thresholds are configuration, not code: changing them takes one `UPDATE`.
- Re-running the script never overwrites an existing settings row.

### Step 7: Outbox table

**What:** `budget_alerts.outbox` holds one row per alert. A row records:
- who: `key_alias`, `user_email`
- what: `threshold_pct`, `spend`, `max_budget`
- which budget period: `period_key` = `budget_reset_at`
- delivery state: `dispatched_at`, `attempts`, `last_error`

It has a `UNIQUE (token, threshold_pct, period_key)` constraint.

**Why:**
- It's a durable queue that commits atomically with LiteLLM's spend write, so a detected alert is never lost.
- The constraint guarantees exactly one row per key, threshold and period, even if many spend writes see the same crossing.
- It doubles as an audit trail of what was alerted, and when.

### Step 8: Spend trigger

**What:** an `AFTER UPDATE OF spend, max_budget` row trigger on `"LiteLLM_VerificationToken"`. It checks each threshold, lowest first. For any threshold this write crossed, it inserts an outbox row (`ON CONFLICT DO NOTHING`), with the owner's email looked up from `"LiteLLM_UserTable"`. A crossing means the old spend was below the limit and the new spend is at or above it, or `max_budget` changed while spend is already above the limit. The whole body is wrapped in `EXCEPTION … RAISE WARNING`.

**Why:**
- It fires on the exact write where spend crosses a threshold.
- Checking for a crossing, not "is above", means writes that stay above a threshold do no extra work.
- Resolving the email here is what lets the Lambda run without database access.
- The exception guard means a bug in alerting can never fail LiteLLM's spend write.

### Step 9: Dispatcher function

**What:** `budget_alerts.dispatch()` handles one batch of pending rows:
- picks up to 100 with `FOR UPDATE SKIP LOCKED`
- calls `aws_lambda.invoke(..., 'Event')` for each
- on `202`, marks the row dispatched
- on any error, records `attempts` and `last_error`, and leaves the row pending

**Why:**
- Asynchronous `Event` invokes return as soon as Lambda queues the event, so the database never waits on email delivery.
- `SKIP LOCKED` lets overlapping runs work safely, without double-sending.
- Errors stay on the row, so outages heal by themselves on the next run.

### Step 10: pg_cron schedule

**What:** two jobs in `cron.database_name` (default `postgres`):
- `budget-alert-dispatch` runs `dispatch()` every **30 s** in the LiteLLM database
- `budget-alert-outbox-cleanup` deletes dispatched rows older than 90 days, daily

**Why:** something has to drain the outbox, and pg_cron does it with no extra infrastructure. The 30 s interval puts alert latency under a minute (about 10 s for LiteLLM's batch spend flush, plus up to 30 s). Cleanup stops the table growing forever.

### Step 11: Verify end to end

**What:** three checks, in order:
1. **Smoke test:** a direct `aws_lambda.invoke` from psql should return `202` and produce a log line.
2. **Real path:** a spend update that crosses 50%, then 75%, then 90%. Each should appear in the outbox and in CloudWatch Logs within about 30 s.
3. **Scheduler health:** check `cron.job_run_details`.

**Why:** each check isolates one layer: network and IAM, then trigger and outbox, then scheduler. When something fails, you know which step to revisit. The local suite (`test/sql/run.sh`, 13 scenarios) covers the SQL logic before any AWS work.

### Step 12: Operate and upgrade

**What:**
- Watch both failure zones from section 2:
  - **Database side (①)**, which CloudWatch can't see: the **backlog** (pending rows older than 5 min should be 0) and **parked rows** (`attempts >= max_attempts`). Use the queries in the README or `cron.job_run_details`.
  - **Lambda side (②):** the `Errors` and DLQ-depth alarms. Set `alarm_sns_topic_arn` so they actually notify someone.
- After every LiteLLM upgrade, re-run `scripts/apply-sql.sh`. It's idempotent.

**Why:**
- The flow is asynchronous, so failures don't surface to users. These signals are how you find out.
- The trigger is attached to a table LiteLLM owns. A LiteLLM migration that recreates the table would silently remove the trigger, and re-applying puts it back.

### Step 13: Go live with SES (next)

**What:**
1. Verify a sending domain in SES and request production access.
2. In `lambda/src/alert.ts`, replace the `log(...)` call with `SendEmailCommand`.
3. Add `SENDER_EMAIL` to the Lambda's environment.
4. Grant `ses:SendEmail`, pinned to that sender address.

**Why:** everything upstream is already proven with logs. The only change is the delivery mechanism, and nothing on the database side changes. Errors from SES propagate, so Lambda's retries and the DLQ apply to email failures too.

---

## 5. Guarantees and limits

| | |
|---|---|
| ✅ Never blocks LiteLLM | No network calls in the write transaction, and trigger errors are downgraded to warnings |
| ✅ Once per threshold per period | Enforced by the `UNIQUE` constraint, and re-armed by a budget reset |
| ✅ Self-healing dispatch | A failed invoke leaves the row pending, retried every 30 s up to `max_attempts` |
| ✅ Failures are captured | Before Lambda: kept in the outbox (`last_error`). Inside Lambda: 2 retries, then the SQS DLQ plus alarms |
| ⚠️ Partial observability | CloudWatch alarms cover the Lambda side only. The outbox backlog needs a query, or a custom metric. Alarms need an SNS topic to notify anyone |
| ✅ Least privilege | RDS can invoke one function. The Lambda has no DB access or LiteLLM key |
| ⚠️ Coupled to LiteLLM's schema | Pin the LiteLLM version and re-run tests and `apply-sql.sh` on upgrade |
| ⚠️ Key budgets only | Budgets from a linked `budget_id`, and team, user or org budgets, aren't covered |
| ⚠️ At-least-once delivery | Once SES is wired in, a Lambda retry after a successful send can produce a rare duplicate |
