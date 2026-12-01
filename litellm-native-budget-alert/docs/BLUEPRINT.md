# Blueprint: LiteLLM Budget Alerts via Native Soft Budgets and Webhooks

A one-page overview of what we're building, the order it's built in, and why each piece exists.

For the detail behind each part:
- [`LAB.md`](LAB.md): hands-on, command by command
- [`../README.md`](../README.md): deploy and operate
- [`../../rds-budget-alert/`](../../rds-budget-alert/): the alternative design, where the database detects the crossing (compared in section 6)

---

## 1. The big picture

**Problem.** LiteLLM virtual keys have a `max_budget`. When a key runs out, its requests are rejected, and nobody hears about it before that happens.

**Goal.** Email the key owner as spend approaches the limit:
- when spend passes the key's **soft budget**, which you choose per key, for example 50% of `max_budget`
- at **85%** of `max_budget`
- when the budget is **exhausted** (100%)
- **once** per key and alert, even with several LiteLLM replicas
- with no custom code inside LiteLLM

**Idea.** LiteLLM already knows when a key crosses these lines: it checks the key's budget on every request. Its built-in alerting can POST each crossing as JSON to a webhook. So turn that webhook into email with a small, fully managed AWS pipeline.

![Architecture](architecture.png)

```
 App ──▶ LiteLLM proxy ──(budget check on every request)──┐
            │  alerting: ["webhook"]                       │ spend ≥ soft_budget / 85% / 100%
            ▼                                              ▼
       PostgreSQL (spend)                      POST $WEBHOOK_URL  (JSON, no auth header)
                                                           │
                       ┌───────────────────────────────────┘
                       ▼
            API Gateway  POST /hooks/{secret}   validate → SendMessage → 200
                       │
                       ▼
            SQS events queue ──(5 failures)──▶ SQS DLQ ──▶ CloudWatch alarm ──▶ SNS
                       │
                       ▼
            λ budget mailer ──conditional put──▶ DynamoDB (dedup, TTL 24 h)
                       │
                       ▼
            Amazon SES ──▶ key owner (+ CC list)
```

**Four ideas carry the design:**

| Idea | What it means | Why |
|---|---|---|
| **Let LiteLLM detect** | Use the key's `soft_budget` and `max_budget`, plus `alerting: ["webhook"]` | No database trigger, no polling, no coupling to LiteLLM's internal tables. It's a supported feature, configured in `config.yaml` |
| **Queue first, process later** | API Gateway writes the body straight into SQS and answers `200` | LiteLLM's webhook call takes milliseconds and never waits for email. SQS absorbs bursts and retries failures |
| **Dedup at the consumer** | A conditional write to DynamoDB, keyed by key + alert + budget value | LiteLLM's dedup is in memory, per replica and per process. A restart or a second replica sends the same alert again |
| **The URL is the credential** | Only `POST /hooks/<40-char secret>` exists, optionally allowlisted to LiteLLM's egress IPs | LiteLLM's webhook can't send an auth header |

---

## 2. What LiteLLM actually sends

These facts were verified against LiteLLM's source and against a running proxy in Part 1 of the lab. The payloads are saved in `lambda/test/fixtures/`.

**Configuration:** `general_settings.alerting: ["webhook"]`, the env var `WEBHOOK_URL`, and `alert_types` must include `budget_alerts`.

**Request:**
- `POST`, `Content-type: application/json`
- no custom headers, and no auth
- only HTTP `200` counts as delivered

**The checks:** on every request, LiteLLM's auth step compares the key's (cached) spend with its budgets. A crossing fires an alert in the background and never blocks the request. Requests to zero-cost models skip the check.

| LiteLLM `event` | Fires when | Our alert |
|---|---|---|
| `soft_budget_crossed` | spend ≥ the key's `soft_budget` | **soft_budget** |
| `threshold_crossed` | ≤ 15% of `max_budget` left (**85%** used); ≤ 5% left also uses this name | **threshold** (one email; see below) |
| `budget_crossed` | spend ≥ `max_budget`, on the first rejected request | **exhausted** |
| `projected_limit_exceeded`, or any event with `projected_spend` set | A forecast that the soft budget will be exceeded | ignored: `user_email` is null and `max_budget` holds the *soft* budget |

**The payload** (abridged, from a real run):

```json
{
  "event": "soft_budget_crossed",
  "event_group": "key",
  "event_message": "Key Budget: Total Soft Budget:`0.5`",
  "spend": 0.504,
  "max_budget": 1,
  "soft_budget": 0.5,
  "token": "8ed5168c…",
  "key_alias": "alice-dev",
  "user_id": "alice",
  "user_email": "alice@example.com",
  "projected_spend": null,
  "projected_exceeded_date": null
}
```

- **`token`** is the **hashed** key, never the `sk-…` secret.
- **`user_email`** comes from the key owner's user record, so create keys with a `user_id` whose user has a `user_email`.

**How LiteLLM dedups:**
- It caches `budget_alerts:{event}:{key}` for `budget_alert_ttl` (24 h), in process memory. It uses Redis only if one is configured.
- So these alerts repeat: one per replica, one per worker process, and one after each restart. In the lab, a restart re-sent `soft_budget_crossed` twice within the same second.
- **Side effect 1:** both 85% and 95% are named `threshold_crossed`, so the 95% alert is suppressed. You get one "almost out" email.
- **Side effect 2:** a forecast can arrive with the name `budget_crossed`. That uses up the `budget_crossed` slot, so the real 100% alert may be suppressed for 24 h on keys that have a soft budget.

---

## 3. Build steps at a glance

| # | Step | Layer | Done by |
|---|---|---|---|
| 1 | Turn on webhook alerting | LiteLLM | `config.yaml` + `WEBHOOK_URL` |
| 2 | Give keys a soft budget | LiteLLM | `/key/generate` with `soft_budget` and `max_budget` |
| 3 | Webhook endpoint | AWS | Terraform: API Gateway REST API, secret path, validator |
| 4 | Queue and dead-letter queue | AWS | Terraform: SQS |
| 5 | Dedup table | AWS | Terraform: DynamoDB with TTL |
| 6 | Mailer Lambda | AWS | `lambda/` + Terraform |
| 7 | Email sending | AWS | SES identity (Terraform) + verification click |
| 8 | Alarms | AWS | Terraform: CloudWatch, optional SNS |
| 9 | Verify end to end | All | `scripts/send-test-webhook.sh`, `scripts/spend.sh`, CloudWatch Logs, inbox |
| 10 | Production hardening | All | Section 4, step 10 |

Steps 3–8 come from one `terraform apply`. Steps 1–2 are LiteLLM configuration, with no code.

---

## 4. Each step: what it does and why

### Step 1: Turn on webhook alerting

**What:** in `config.yaml`:

```yaml
general_settings:
  alerting: ["webhook"]
  alert_types: ["budget_alerts"]
  alerting_args:
    budget_alert_ttl: 86400
```

Then set `WEBHOOK_URL` to the Terraform output `webhook_url`.

**Why:**
- `webhook` is the only alerting channel that posts structured JSON to an arbitrary URL.
- Limiting `alert_types` to `budget_alerts` keeps other alerts off this pipeline, such as slow requests, outages and spend reports.
- `budget_alert_ttl` is LiteLLM's own repeat window per process.

### Step 2: Give keys a soft budget

**What:** create keys with both limits, and with an owner whose user record has an email:

```bash
curl -X POST $LITELLM/user/new     -d '{"user_id":"alice","user_email":"alice@example.com"}' …
curl -X POST $LITELLM/key/generate -d '{"user_id":"alice","key_alias":"alice-dev","max_budget":100,"soft_budget":50}' …
```

**Why:**
- `soft_budget` is the early warning. It never blocks traffic, and you choose it per key. A common convention is 50% of `max_budget`.
- The 85% and 100% alerts come from `max_budget` automatically.
- The owner's `user_email` travels in the payload, so the mailer needs no database access and no LiteLLM admin key.

### Step 3: Webhook endpoint (API Gateway)

**What:** a regional REST API that exposes only `POST /v1/hooks/<secret>`:
- A request validator rejects bodies without `event` (string) and `spend` (number), with `400`.
- A direct **AWS service integration** calls `sqs:SendMessage` with the raw body, using an IAM role that can do nothing else.
- On success it returns `200 {"accepted":true}`. If SQS fails, it returns `500`.
- Throttling: 20 requests/s, burst 50.
- An optional resource policy limits callers to `allowed_source_cidrs`.

**Why:**
- **No Lambda in the request path.** The response is fast and doesn't depend on our code. Malformed traffic is turned away for free.
- **The URL is the secret.** LiteLLM can't send auth headers, so a 40-character random path segment stands in for a bearer token. Any other path gets `403`. Add the IP allowlist when LiteLLM's egress IPs are fixed, for example NAT gateway EIPs.
- **The status codes are deliberate.** LiteLLM records an alert as sent only on `200`. A `500` makes it try again on the key's next request.

### Step 4: Queue and dead-letter queue (SQS)

**What:**
- `…-events` is encrypted, with a 4-day retention and a 180 s visibility timeout (6× the Lambda timeout).
- After **5** failed receives, a message moves to `…-dlq`, which keeps it for 14 days.

**Why:**
- The queue decouples LiteLLM from email. If SES is slow, or the mailer is broken or being redeployed, webhooks wait safely in the queue.
- Retries happen without any code of ours.
- The DLQ is where repeatedly failing alerts go for inspection, and a single command replays them (`start-message-move-task`).

### Step 5: Dedup table (DynamoDB)

**What:** an on-demand table keyed by `pk = <hashed key>#<alert>#<budget value>`, with TTL attribute `expires_at`, defaulting to 24 h. The Lambda claims the key with `PutItem … ConditionExpression attribute_not_exists(pk) OR expires_at < now`.

**Why:**
- **It makes duplicates harmless.** LiteLLM can send the same alert several times (section 2), and SQS delivers at least once. The conditional write lets exactly one Lambda invocation through.
- **The budget value is part of the key.** Raising a key's budget re-arms its alerts.
- **The TTL matches LiteLLM's 24 h window.** A key that stays above its soft budget gets at most one reminder a day.
- **It costs almost nothing.** A few writes per alert, on demand.

### Step 6: Mailer Lambda

**What:** `lambda/src/` (Node.js 22, arm64, no bundled dependencies, because the runtime ships AWS SDK v3). For each SQS record it:
1. **parses** the event. Invalid JSON is a failure, and ends up in the DLQ.
2. **classifies** it into `soft_budget`, `threshold` or `exhausted`, and **ignores** projected-limit forecasts, non-key events and unknown events.
3. **chooses recipients**: the owner's `user_email`, plus `cc_emails`. If the key has no owner email, it sends to `cc_emails`.
4. **dedups** with DynamoDB.
5. **sends** through SES, or **logs** the email if `sender_email` is empty (log-only mode). If the send fails, it releases the dedup claim and reports *only that record* as failed (`ReportBatchItemFailures`), so SQS retries just that one.

Concurrency is capped at 2, which keeps the send rate within SES limits.

**Why:** all the AWS-specific behaviour lives here, and it's tested with the real payloads LiteLLM produced (`npm test`, 10 tests). Log-only mode lets you prove the whole path before SES is ready.

### Step 7: Email sending (SES)

**What:** Terraform creates an SES email identity for `sender_email`, and AWS mails a verification link to that address. The Lambda's policy allows only `ses:SendEmail` with `ses:FromAddress = sender_email`.

**Why:** SES is the managed email service. In the **sandbox**, SES delivers only *to* verified addresses (and at most 1 message/s), which is enough for the lab. For production, verify a domain with DKIM and request production access.

### Step 8: Alarms

| Alarm | Fires when | Means |
|---|---|---|
| `…-api-5xx` | API Gateway 5XX > 0 | Webhooks couldn't be queued. LiteLLM retries, but check the IAM role and the queue |
| `…-queue-backlog` | Oldest message > 5 min | The mailer is down, throttled, or failing and retrying |
| `…-errors` | Lambda `Errors` > 0 | The mailer crashed, timed out or failed to start. Per-message failures are *reported* to SQS instead, and show up as queue backlog and DLQ depth |
| `…-dlq-not-empty` | DLQ depth > 0 | An alert failed 5 times and was **not sent** |

**Why:** the flow is asynchronous, so failures never reach a user. The alarms are how you find out. They notify only if `alarm_sns_topic_arn` is set.

### Step 9: Verify end to end

Check each layer in order:
1. **Unit tests:** `npm test` covers the Lambda logic.
2. **Endpoint and queue:** `scripts/send-test-webhook.sh <webhook_url>` should return `HTTP 200`, then show `email sent` in the logs and the email in your inbox. A replay should show `duplicate, skipped`.
3. **Real path:** point LiteLLM at the URL and run `scripts/spend.sh` until each alert arrives.

**Why:** each check isolates one layer, so when something fails you know where to look.

### Step 10: Production hardening

- **Network:**
  - LiteLLM on ECS/EKS reaches the API through a NAT gateway; put its EIPs in `allowed_source_cidrs`.
  - For a fully private path, switch the API to `PRIVATE`, with an `execute-api` VPC endpoint.
- **Secrets:** keep `WEBHOOK_URL` in Secrets Manager, injected into the task. Rotate it with `terraform apply -replace=random_password.path_secret`.
- **LiteLLM replicas:** configure Redis for LiteLLM, which shares its alert cache and cuts duplicates. The DynamoDB dedup stays as the guarantee.
- **SES:** use a verified domain with DKIM/DMARC and production access. Add a configuration set for bounce and complaint handling.
- **Budget resets:** `budget_duration` resets spend. If keys reset more often than daily, lower `dedup_ttl_hours` and `budget_alert_ttl` to match.

---

## 5. Guarantees and limits

| | |
|---|---|
| ✅ No custom code in LiteLLM | Only configuration: `alerting`, `WEBHOOK_URL`, and per-key `soft_budget` |
| ✅ Never slows LiteLLM | The alert is a background task. API Gateway answers once SQS has the message |
| ✅ No lost alerts after a `200` | The message is durable in SQS. Failures retry 5×, then go to the DLQ plus an alarm |
| ✅ One email per key / alert / budget per 24 h | DynamoDB conditional write, across replicas, restarts and SQS redelivery |
| ✅ Least privilege | API Gateway can only `SendMessage` to one queue. The Lambda can only use its queue and its table, and send from one address |
| ⚠️ Fixed native thresholds | Soft budget (your choice), then 85% and 100%. The 95% alert shares a name with 85% and is suppressed. Arbitrary 50/75/90 steps need the [database design](../../rds-budget-alert/) |
| ⚠️ 100% alert can be swallowed | On keys with a soft budget, a forecast may use the `budget_crossed` slot first (section 2). The 85% email warns that rejection comes next |
| ⚠️ Alert needs traffic | The check runs on a request. Lag ≈ spend batch write (~10 s) + key cache TTL (60 s default) + the next request |
| ⚠️ URL-as-secret | Anyone with the URL can post fake alerts, which are emails to addresses in the payload. Add the IP allowlist or a private API in production |
| ⚠️ Key budgets only | Team and user budget webhooks arrive too, but are ignored (`event_group` ≠ `key`) |

---

## 6. Compared with the RDS-trigger design

| | **Native soft budget + webhook** (this) | **RDS trigger + outbox** ([`rds-budget-alert`](../../rds-budget-alert/)) |
|---|---|---|
| Detection | LiteLLM's own budget check | PostgreSQL trigger on LiteLLM's table |
| Thresholds | Soft budget (per key), 85%, 100% | Any list, e.g. 50/75/90 |
| Coupling | Supported config and webhook payload | LiteLLM's internal schema; re-apply after upgrades |
| Database requirements | None (any Postgres) | RDS/Aurora, `aws_lambda`, pg_cron, a reboot |
| Duplicates | Expected from LiteLLM; removed by DynamoDB | Prevented by a `UNIQUE` constraint |
| Budget reset awareness | Time window (24 h) | Exact, by `budget_reset_at` period |
| AWS pieces | API Gateway, SQS, Lambda, DynamoDB, SES | IAM role on RDS, Lambda, SQS DLQ, SES |

Choose this design when supported, upgrade-safe configuration matters more than custom thresholds.
