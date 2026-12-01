# litellm-native-budget-alert

Emails a LiteLLM virtual-key owner when the key passes its **soft budget**, reaches **85%** of its `max_budget`, and when the budget is **exhausted**. Detection is LiteLLM's own: its built-in budget alerting POSTs a webhook, and a serverless AWS pipeline turns that webhook into an email.

**Start here:** [`docs/BLUEPRINT.md`](docs/BLUEPRINT.md) (big picture, steps, guarantees). **Hands-on lab:** [`docs/LAB.md`](docs/LAB.md). Alternative design with custom thresholds (database trigger): [`../rds-budget-alert/`](../rds-budget-alert/).

![Architecture](docs/architecture.png)

```
LiteLLM proxy ──(budget check on each request: soft / 85% / 100%)──▶ POST $WEBHOOK_URL
                                                                          │
      API Gateway  POST /v1/hooks/{secret} ── validate ── SendMessage ────┘ → 200
                                     │
                                     ▼
      SQS events ──(5 failures)──▶ SQS DLQ ──▶ alarm
                                     │
                                     ▼
      λ mailer ── filter forecasts ── dedup (DynamoDB) ── SES ──▶ key owner (+ CC)
```

- **No custom code in LiteLLM.** It's configuration only: `alerting: ["webhook"]`, `WEBHOOK_URL`, and a `soft_budget` on each key.
- **LiteLLM never waits on email.** API Gateway writes straight to SQS and answers `200`.
- **One email per key, alert and budget per 24 h.** LiteLLM resends alerts per replica and after restarts, and a DynamoDB conditional write removes those duplicates.
- **The URL is the credential.** LiteLLM's webhook can't send auth headers, so the path carries a 40-character secret. Optionally, an IP allowlist and a private API add more protection.

## Layout

| Path | What |
|---|---|
| `docs/` | Blueprint, hands-on lab, AWS diagram (`architecture.drawio` is editable; `architecture.png` is the render) |
| `local/` | Docker Compose lab stack: Postgres, LiteLLM (`config.yaml`) and a webhook echo server |
| `lambda/` | TypeScript mailer and unit tests; `test/fixtures/` holds real LiteLLM webhook bodies |
| `infra/` | Terraform: API Gateway → SQS (+ DLQ) → Lambda, DynamoDB dedup table, SES identity, alarms |
| `scripts/spend.sh` | Burns a key's budget through the lab's priced fake model |
| `scripts/send-test-webhook.sh` | POSTs a captured webhook to any URL, the way LiteLLM does |

## Deploy

```bash
(cd lambda && npm ci && npm test)                # builds lambda/build/src

cp infra/terraform.tfvars.example infra/terraform.tfvars   # edit: region, sender_email, cc_emails
terraform -chdir=infra init
terraform -chdir=infra apply
terraform -chdir=infra output -raw webhook_url   # → LiteLLM's WEBHOOK_URL (secret)
```

Click the SES verification link sent to `sender_email`. Leave `sender_email = ""` for log-only mode, where emails are written to CloudWatch Logs instead of being sent.

LiteLLM `config.yaml`:

```yaml
general_settings:
  alerting: ["webhook"]
  alert_types: ["budget_alerts"]
```

Set `WEBHOOK_URL` in the proxy's environment, then create keys with an owner who has an email:

```bash
curl -X POST $LITELLM/user/new     -H "Authorization: Bearer $MASTER" -d '{"user_id":"alice","user_email":"alice@example.com"}'
curl -X POST $LITELLM/key/generate -H "Authorization: Bearer $MASTER" -d '{"user_id":"alice","max_budget":100,"soft_budget":50}'
```

Smoke test: `USER_EMAIL=<verified address> scripts/send-test-webhook.sh "$(terraform -chdir=infra output -raw webhook_url)"`.

## Configuration

| Terraform variable | Default | Meaning |
|---|---|---|
| `sender_email` | `""` | SES From address. Empty means log-only |
| `cc_emails` | `[]` | Copied on every alert. Used as the recipients when a key has no owner email |
| `dedup_ttl_hours` | `24` | One email per key, alert and budget within this window. Match it to `budget_alert_ttl` and to your budget resets |
| `allowed_source_cidrs` | `[]` | LiteLLM egress IPs allowed to call the webhook. Empty means anyone with the URL |
| `lambda_max_concurrency` | `2` | Caps the send rate for SES |
| `alarm_sns_topic_arn` | `""` | Where alarms notify |

## Operate

| Check | Signal |
|---|---|
| Webhooks not being queued | Alarm `…-api-5xx` |
| Mailer behind or failing | Alarm `…-queue-backlog`, which fires when the oldest message is more than 5 min old |
| Mailer crashing | Alarm `…-errors` |
| Alerts that failed 5 times (not sent) | Alarm `…-dlq-not-empty`. Inspect the DLQ, fix the cause, then `aws sqs start-message-move-task --source-arn <dlq arn>` |
| What was sent or skipped | `aws logs tail /aws/lambda/<name>`. Each message logs `email sent`, `duplicate, skipped` or `ignored` |
| Re-send an alert | Delete its `<token>#<alert>#<budget>` item from the dedup table, then replay the webhook |

## Test locally

```bash
(cd lambda && npm ci && npm test)                     # 10 tests against real LiteLLM payloads
docker compose -f local/compose.yaml up -d            # LiteLLM + echo server: see LAB.md Part 1
```

## Limitations

- **Native thresholds only.** You get the soft budget (set per key), 85% and 100%. LiteLLM's 95% alert shares an event name with 85%, so its dedup suppresses it.
- **The 100% alert can be missed on keys with a soft budget.** A projected-limit forecast can use the `budget_crossed` dedup slot first, for 24 h.
- **Alerts need traffic.** The check runs on requests, against spend refreshed about every 10 s (batch write) plus up to 60 s (key cache).
- **Key budgets only.** Team, user and customer events are ignored.
- **Depends on LiteLLM's event names.** Pin the LiteLLM version, and re-run the lab's Part 1 after upgrades. The payload fixtures make any change visible.
