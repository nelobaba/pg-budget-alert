# Architecture: LiteLLM Budget Alerts (50 / 75 / 90%) via RDS Callback

Diagram source: [`architecture.drawio`](architecture.drawio) (editable in draw.io / diagrams.net). Rendered: [`architecture.png`](architecture.png).

![RDS callback architecture](architecture.png)

> **Current implementation: log-only.** Steps ⑦–⑧ (Lambda → SES → inbox) are the target state. Today the Lambda renders the email and writes it to CloudWatch Logs, and its role has no SES permission. Build it step by step with [`LAB.md`](LAB.md). Part 3 of the lab covers switching to SES.

## 1. What it does

When a LiteLLM virtual key's `spend` reaches **50%, 75% or 90% of its `max_budget`**, the key owner gets **one** email per threshold for that budget period. If a single spend write jumps past several thresholds, only the highest is sent. Thresholds are configurable in `budget_alerts.settings`. Detection happens in the LiteLLM database itself, which is Amazon RDS for PostgreSQL. Nothing polls LiteLLM, and LiteLLM's code and configuration stay unchanged.

## 2. Components

| # | Component | AWS service / object | Role | Defined in |
|---|---|---|---|---|
| 1 | LiteLLM Proxy *(existing)* | ECS / EKS / EC2 | Serves LLM traffic, tracks spend per key, batch-writes spend to the DB about every 10 s (`PROXY_BATCH_WRITE_AT`) | n/a |
| 2 | LiteLLM database *(existing)* | **Amazon RDS for PostgreSQL** | Source of truth for `spend`, `max_budget`, `budget_reset_at` | n/a |
| 3 | Spend trigger | PL/pgSQL row trigger on `"LiteLLM_VerificationToken"` | Detects threshold crossings (highest first) and writes outbox rows. Makes no AWS calls | `sql/001_outbox_and_trigger.sql` |
| 4 | Outbox | Table `budget_alerts.outbox` | Durable queue of alerts. `UNIQUE (key, threshold, period)` enforces once per budget period | `sql/001_outbox_and_trigger.sql` |
| 5 | Dispatcher | **pg_cron** job → `budget_alerts.dispatch()` | Every 30 s, sends pending rows to Lambda and records success or failure | `sql/002_dispatcher.sql`, `sql/003_schedule.sql` |
| 6 | RDS → Lambda bridge | `aws_lambda` extension + IAM role (feature `Lambda`) | Lets the DB invoke Lambda asynchronously (`InvocationType=Event`) | `sql/000_extensions.sql`, `infra/main.tf` |
| 7 | Network path | **VPC interface endpoint** for Lambda (or a NAT gateway) | Private route from the RDS subnets to the Lambda API | `infra/main.tf` (optional) |
| 8 | Mailer | **AWS Lambda** `budget-alert-mailer` (Node.js 22, arm64) | Validates the payload, renders the email, **logs it** (calls SES in the target state) | `lambda/src/alert.ts` |
| 9 | Email | **Amazon SES** (v2 API) | Delivers to the owner, with an optional CC list | Verified identity (pre-existing) |
| 10 | Failure capture | **Amazon SQS** DLQ | Receives events that still fail after Lambda's 2 async retries | `infra/main.tf` |
| 11 | Monitoring | **CloudWatch** alarms → **SNS** | Alarms on Lambda `Errors` > 0 and on DLQ depth > 0 | `infra/main.tf` |

## 3. Flow

```mermaid
sequenceDiagram
    autonumber
    participant App as App (virtual key)
    participant LL as LiteLLM Proxy
    participant DB as RDS: LiteLLM_VerificationToken
    participant T as Trigger
    participant O as budget_alerts.outbox
    participant C as pg_cron → dispatch()
    participant L as Lambda mailer
    participant SES as Amazon SES
    participant U as Key owner

    App->>LL: LLM request
    LL->>DB: UPDATE spend (batched, ~10 s)
    DB->>T: AFTER UPDATE OF spend, max_budget
    alt spend just crossed 50 / 75 / 90% × max_budget
        T->>O: INSERT highest crossed + lower ones as superseded (ON CONFLICT DO NOTHING)
    end
    Note over DB,O: same transaction as LiteLLM's write. No network calls.
    loop every 30 s
        C->>O: SELECT pending … FOR UPDATE SKIP LOCKED
        C->>L: aws_lambda.invoke(payload, 'Event')  → 202
        C->>O: SET dispatched_at = now()
    end
    L->>SES: SendEmail (owner + CC)
    SES->>U: "alice-dev has used 50% of its budget"
```

The numbers match the ①–⑨ labels in the diagram:

1. **Request.** An app calls the LLM through LiteLLM with its virtual key.
2. **Spend write.** LiteLLM flushes accumulated spend with an `UPDATE` on `"LiteLLM_VerificationToken"`.
3. **Trigger.** The row trigger fires when `spend` or `max_budget` changes.
4. **Detect and record.** The trigger checks the thresholds from highest to lowest. For each one the key has just crossed (or that `max_budget` changed and spend is already above), it inserts an outbox row. The highest is the alert to send. Lower thresholds crossed in the same write are stored with `superseded_by` set, so they're never sent and can't fire later. It looks up the owner's email in `"LiteLLM_UserTable"` at the same time.
5. **Dispatch.** pg_cron runs `budget_alerts.dispatch()`, which locks up to 100 pending rows with `SKIP LOCKED`, so overlapping runs never double-send.
6. **Invoke.** Each row is sent to Lambda with `aws_lambda.invoke(..., 'Event')`, using the RDS instance's IAM role, over the Lambda VPC endpoint. A 202 response marks the row dispatched.
7. **Send.** The Lambda builds a plain-text and HTML email and calls `ses:SendEmail`.
8. **Deliver.** SES delivers the email to the key owner and the optional CC list.
9. **Failure path.** If the Lambda throws (for example on SES throttling), Lambda retries twice. After that the event goes to the SQS DLQ, and the DLQ alarm notifies ops through SNS.

## 4. Payload contract (RDS → Lambda)

Built by `budget_alerts.payload()`. The key hash is deliberately **not** included.

```json
{
  "outbox_id": 42,
  "key_alias": "alice-dev",
  "user_id": "alice",
  "user_email": "alice@example.com",
  "threshold_pct": 50,
  "spend": 50.12,
  "max_budget": 100,
  "period_key": "2026-12-01 00:00:00"
}
```

## 5. Why this shape

| Decision | Reason |
|---|---|
| **Outbox instead of calling Lambda from the trigger** | The trigger runs inside LiteLLM's spend transaction. A network call there would slow every spend write, and if Lambda were unreachable it would make LiteLLM's write **fail**. An outbox insert is local, cheap and atomic with the spend change. |
| **Highest threshold only on a multi-threshold jump** | LiteLLM batches spend writes, so one write can move a key from 40% to 95%. Sending only "90%" avoids three emails in the same minute. Storing the lower rows as superseded keeps the dedup state complete. |
| **Dedup with a DB `UNIQUE` constraint** | Exactly one row per key, threshold and budget period, with no cache or external state store. When LiteLLM resets a budget (`spend = 0`, new `budget_reset_at`), a new period begins, so the key alerts again automatically. |
| **Trigger errors are swallowed as `WARNING`** | Alerting must never break billing and spend tracking. |
| **Async invoke (`Event`)** | The dispatcher only waits for Lambda to accept the event (202), not for SES. Lambda handles retries and the DLQ. |
| **Owner email resolved in SQL** | The Lambda needs no DB credentials, no VPC attachment and no LiteLLM admin key. With SES, its only extra permission is `ses:SendEmail`. |
| **Separate `budget_alerts` schema** | LiteLLM's Prisma migrations manage `public` only, so they never alter or drop these objects. |

## 6. Failure modes

| Failure | What happens | Recovery |
|---|---|---|
| Trigger raises (bug, missing table) | `WARNING` in the DB log. LiteLLM's write succeeds, but no alert is recorded for that write | Fix and re-run `scripts/apply-sql.sh` |
| Lambda unreachable (network, IAM, throttling) | `dispatch()` records `attempts` and `last_error`, and the row stays pending | Retried every 30 s, up to `max_attempts` (10) |
| SES rejects or throttles | Lambda throws, then 2 async retries, then the SQS DLQ | DLQ alarm. Replay from the DLQ, or reset the outbox row |
| pg_cron stopped | Rows accumulate as pending | Backlog query in the README. Check `cron.job_run_details` |
| Key has no owner email | Sent to `CC_EMAILS`. If that's empty, logged and skipped | Set `user_email` on the LiteLLM user |
| LiteLLM upgrade recreates the table | Trigger disappears | Re-run `scripts/apply-sql.sh` (idempotent) after every upgrade |

Delivery semantics: **exactly-once detection**, and **at-least-once** delivery from the dispatcher to Lambda. A rare duplicate email is possible if SES accepts the send but the Lambda fails before returning.

## 7. Security

- **RDS invoke role**: assumed by `rds.amazonaws.com`, feature `Lambda`. It allows only `lambda:InvokeFunction` on the mailer ARN.
- **Lambda execution role**: today, `sqs:SendMessage` to the DLQ plus basic logging. With SES, add `ses:SendEmail` on the SES identity, with `ses:FromAddress` pinned to the sender.
- **No secrets in the flow**: there are no DB credentials or LiteLLM keys in Lambda, and the key hash isn't sent in the payload.
- **Network**: RDS reaches Lambda through an interface endpoint. That requires `rds.custom_dns_resolution = 1`, and the endpoint's security group allows 443 only from the RDS security group.
- **Least DB privilege**: the trigger is `SECURITY DEFINER` with a fixed `search_path`, so LiteLLM's DB user needs no grants on `budget_alerts`.

## 8. Latency and cost

- **Latency** from the request that crosses a threshold to the email being sent: about 10 s (LiteLLM flush) + ≤ 30 s (pg_cron) + about 1 s (Lambda + SES), so **under 1 minute**.
- **Cost**: Lambda and SES are pay-per-alert (fractions of a cent). The trigger adds one row-level check per key per spend flush. The VPC endpoint (about $7–8 per month per AZ) is the only fixed cost, and you don't need it if a NAT gateway already exists.

## 9. Related

- [`../README.md`](../README.md): deploy, configure, operate, test.
- [`../../litellm-50pct-budget-email-alerts.md`](../../litellm-50pct-budget-email-alerts.md): comparison with LiteLLM-native email alerts and the scheduled poller.
- [`../../budget-alert-architecture.md`](../../budget-alert-architecture.md): the EventBridge poller alternative.
