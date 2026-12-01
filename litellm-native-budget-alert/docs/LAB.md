# Lab: Budget Alert Emails with LiteLLM's Native Soft Budget and a Webhook

**Goal:** when a LiteLLM virtual key passes its **soft budget**, reaches **85%** of its `max_budget`, or **runs out**, its owner gets an email. LiteLLM detects the crossing itself and POSTs a webhook. AWS turns the webhook into an email: API Gateway → SQS → Lambda → SES.

| | |
|---|---|
| **Time** | Part 1: about 30 min (local, free). Part 2: about 45 min (AWS, well under $0.10) |
| **You will build** | A LiteLLM proxy with webhook alerting, then an API Gateway → SQS → Lambda → DynamoDB → SES pipeline |
| **Big picture** | [`BLUEPRINT.md`](BLUEPRINT.md). Keep the diagram open while you work |

![Architecture](architecture.png)

> **What's different from the [RDS lab](../../rds-budget-alert/docs/LAB.md):** no database trigger and no RDS features. LiteLLM's own budget check is the detector, so LiteLLM's database can be any PostgreSQL. In this lab it's a container on your laptop.

---

## Prerequisites

| Tool | Check | Used in |
|---|---|---|
| Docker with Compose v2 | `docker compose version` | Parts 1 and 2 |
| Node.js 22 + npm | `node --version` | Parts 1 and 2 |
| `curl`, `python3` | `python3 --version` | Parts 1 and 2 (the scripts use them for JSON) |
| AWS CLI v2, credentials for a **sandbox** account | `aws sts get-caller-identity` | Part 2 |
| Terraform ≥ 1.5 | `terraform version` | Part 2 |
| An email inbox you can read | n/a | Part 2 (SES sends to it) |

Run every command from the project root:

```bash
cd litellm-native-budget-alert
```

Repository map:

```
local/compose.yaml         ← Part 1: Postgres + LiteLLM + webhook echo server
local/config.yaml          ← LiteLLM config: webhook alerting + a priced fake model
local/webhook-echo.mjs     ← prints each webhook (stands in for API Gateway in Part 1)
lambda/src/alert.ts        ← classify the event, pick recipients, render the email
lambda/src/process.ts      ← per-message flow: dedup → send → retry semantics
lambda/src/handler.ts      ← AWS wiring: SQS batch, DynamoDB, SES
lambda/test/fixtures/      ← real webhook bodies captured from LiteLLM
infra/                     ← Terraform for Part 2
scripts/spend.sh           ← burn a key's budget with fake requests
scripts/send-test-webhook.sh ← POST a captured webhook to any URL
```

---

## Part 1: See LiteLLM's budget webhooks locally

You run LiteLLM with webhook alerting pointed at a tiny echo server, and watch exactly what it sends, and when.

### Step 1: Read the LiteLLM config

Open `local/config.yaml`. Two parts matter.

**A fake model that costs money.** No LLM provider is called: `mock_response` answers locally. The model still has prices, so every request adds to the key's spend:

```yaml
- model_name: fake-gpt
  litellm_params:
    model: openai/fake-gpt
    mock_response: "Hello from the budget lab."
    input_cost_per_token: 0.001
    output_cost_per_token: 0.001
```

A mock reply reports about 8 prompt and 20 completion tokens, so each request costs about **$0.028**.

> Prices must be non-zero. LiteLLM skips budget checks, and so alerts, for zero-cost models.

**Webhook alerting:**

```yaml
general_settings:
  alerting: ["webhook"]          # POST each alert as JSON to $WEBHOOK_URL
  alert_types: ["budget_alerts"] # only budget events
  alerting_args:
    budget_alert_ttl: 86400      # LiteLLM's own dedup window
  proxy_batch_write_at: 5        # lab only: flush spend every ~5 s (default 10)
  user_api_key_cache_ttl: 10     # lab only: re-read key spend every 10 s (default 60)
```

The two "lab only" settings make alerts show up within seconds rather than about a minute. The URL comes from the `WEBHOOK_URL` environment variable, which `compose.yaml` sets to `http://webhook-echo:8080/hooks/local`.

### Step 2: Start the stack

```bash
docker compose -f local/compose.yaml up -d
until curl -sf localhost:4000/health/liveliness >/dev/null; do sleep 2; done; echo ready
```

The first start pulls the images and runs LiteLLM's migrations, which takes 1–2 minutes.

In a **second terminal**, follow the webhook echo server. Leave this running for the rest of Part 1:

```bash
docker compose -f local/compose.yaml logs -f --no-log-prefix webhook-echo
```

**✅ Checkpoint 1:**
- The first terminal printed `ready`.
- The second shows `webhook-echo listening on :8080`.

### Step 3: Create a user and a key with a soft budget

```bash
export LITELLM_URL=http://localhost:4000 MASTER="Authorization: Bearer sk-lab-master"

curl -s $LITELLM_URL/user/new -H "$MASTER" -H "Content-Type: application/json" \
  -d '{"user_id":"alice","user_email":"alice@example.com"}' >/dev/null

export KEY=$(curl -s $LITELLM_URL/key/generate -H "$MASTER" -H "Content-Type: application/json" \
  -d '{"user_id":"alice","key_alias":"alice-dev","max_budget":1.00,"soft_budget":0.50}' |
  python3 -c 'import sys, json; print(json.load(sys.stdin)["key"])')
echo $KEY
```

The key has a hard limit of $1.00 and an early warning at $0.50. The owner's email lives on the **user** record, and LiteLLM copies it into each alert. A key created without a `user_id`, or for a user with no email, produces alerts with `user_email: null`.

### Step 4: Cross the soft budget

```bash
scripts/spend.sh $KEY 20
```

This prints one status per request (all `200`), then the key's spend. The spend comes from the database, which LiteLLM updates every few seconds, so it can show less than the ~$0.56 actually spent. Within a few seconds, the echo terminal shows a webhook like this:

```json
{
  "spend": 0.504,
  "max_budget": 1,
  "soft_budget": 0.5,
  "token": "8ed5168c3d836bb9…",
  "user_id": "alice",
  "user_email": "alice@example.com",
  "key_alias": "alice-dev",
  "projected_exceeded_date": null,
  "projected_spend": null,
  "event_group": "key",
  "event": "soft_budget_crossed",
  "event_message": "Key Budget: Total Soft Budget:`0.5`"
}
```

If nothing arrives, run `scripts/spend.sh $KEY 2 6`. The check runs **when a request arrives**, against spend that LiteLLM re-reads from the database every few seconds.

**✅ Checkpoint 2:** a `soft_budget_crossed` event with `"user_email": "alice@example.com"` and `"token"` set to a 64-character hash, not your `sk-…` key.

Things to notice:
- **`token` is the hashed key.** It's safe to log and to use as an identifier. The secret key never leaves LiteLLM.
- **Every field is always present.** Unset fields are `null`.
- **There's no authentication.** Look at what the echo server received: just `POST`, with `Content-type: application/json`. LiteLLM's webhook can't add headers, so in Part 2 the secret goes in the URL.

### Step 5: Spot the forecasts, and why the mailer ignores them

You probably also saw one or two webhooks like these:

```
"event": "projected_limit_exceeded",  "max_budget": 0.5, "user_email": null, "projected_spend": 0.868
"event": "budget_crossed",            "max_budget": 0.5, "user_email": null, "projected_spend": 18.2
```

These are **forecasts**. LiteLLM extrapolates the key's spend rate and warns that the **soft** budget will be exceeded. The second one is even named `budget_crossed`, with `max_budget` holding the *soft* budget.

These forecasts are misleading as emails, and they have no recipient. So the mailer drops any event with `projected_spend` set. Find this in `lambda/src/alert.ts`, in `classify()`.

### Step 6: Reach 85% and 100%

```bash
scripts/spend.sh $KEY 20 2
```

The first dozen or so requests return `200`. Then they fail once the budget is spent: LiteLLM answers `Budget has been exceeded!`, which `spend.sh` shows as `422`. In the echo terminal:

```
"event": "threshold_crossed", "spend": 0.868, "max_budget": 1, "user_email": "alice@example.com"
"event_message": "Key Budget: Total Soft Budget:`0.5`15% or less of budget remaining"
```

**✅ Checkpoint 3:** one `threshold_crossed` event at about 85–87% of the budget.

You might expect two more alerts here: one at **95%**, and a `budget_crossed` at 100%. Neither arrives for alice. Both gaps come from how LiteLLM deduplicates alerts: it remembers `budget_alerts:{event}:{key}` for 24 h.
- **95%** uses the same event name as 85% (`threshold_crossed`), so it's suppressed.
- **100%** would be `budget_crossed`. But in Step 5, a *forecast* already used that name for this key.

Prove it with a key that has **no** soft budget, so no forecasts are made:

```bash
curl -s $LITELLM_URL/user/new -H "$MASTER" -H "Content-Type: application/json" \
  -d '{"user_id":"bob","user_email":"bob@example.com"}' >/dev/null
export BOB=$(curl -s $LITELLM_URL/key/generate -H "$MASTER" -H "Content-Type: application/json" \
  -d '{"user_id":"bob","key_alias":"bob-nosoft","max_budget":1.00}' |
  python3 -c 'import sys, json; print(json.load(sys.stdin)["key"])')
scripts/spend.sh $BOB 45 1.5
```

**✅ Checkpoint 4:** for `bob-nosoft`, exactly two events:
- `threshold_crossed` at about 87%
- `budget_crossed` at about 1.008, on the first rejected request, with `"user_email": "bob@example.com"` and `"projected_spend": null`

So the native signals are: **soft budget** (any value you choose), **85%**, and **100%**. The 100% alert is reliable only on keys without a soft budget. The blueprint lists this under [Guarantees and limits](BLUEPRINT.md#5-guarantees-and-limits).

### Step 7: Watch LiteLLM send a duplicate

LiteLLM's dedup lives in process memory. Restart the proxy and send traffic with a key that's over its soft budget, but not yet blocked:

```bash
curl -s $LITELLM_URL/user/new -H "$MASTER" -H "Content-Type: application/json" \
  -d '{"user_id":"carol","user_email":"carol@example.com"}' >/dev/null
export CAROL=$(curl -s $LITELLM_URL/key/generate -H "$MASTER" -H "Content-Type: application/json" \
  -d '{"user_id":"carol","key_alias":"carol-dev","max_budget":1.00,"soft_budget":0.30}' |
  python3 -c 'import sys, json; print(json.load(sys.stdin)["key"])')
scripts/spend.sh $CAROL 14 1          # → soft_budget_crossed for carol-dev

docker compose -f local/compose.yaml restart litellm
until curl -sf localhost:4000/health/liveliness >/dev/null; do sleep 2; done
scripts/spend.sh $CAROL 2 8           # → soft_budget_crossed AGAIN (often twice)
```

**✅ Checkpoint 5:** `carol-dev` has two or more `soft_budget_crossed` events: one before the restart, and at least one after it.

The same thing happens with every extra LiteLLM replica or worker process. It's the reason the AWS side has a **DynamoDB dedup table**: the Lambda claims `token#alert#budget` with a conditional write, and only the first claim sends an email.

### Step 8: Test the mailer against what you just saw

The webhooks you watched are saved as fixtures in `lambda/test/fixtures/`. Run the Lambda's unit tests against them:

```bash
(cd lambda && npm ci && npm test)
```

**✅ Checkpoint 6:** `pass 10`, `fail 0`. Read `lambda/test/mailer.test.ts`. Each test matches something you saw in Steps 4–7:

| Test | Lab step |
|---|---|
| soft budget crossed: emails the owner, CCs the lead | 4 |
| projected-limit forecasts are ignored, including the one named budget_crossed | 5 |
| threshold crossed (85%) and budget exhausted render their own subjects | 6 |
| a replayed webhook is sent once | 7 |
| a failed send releases the dedup key so the retry can send | Part 2, Step 14 |

Leave the stack running for Part 2.

---

## Part 2: Deliver real email on AWS

> ⚠️ **Use a sandbox account.** This part creates an API Gateway API, two SQS queues, a Lambda function, a DynamoDB table, an SES identity, IAM roles and CloudWatch alarms. All of them are pay-per-use, so the lab costs a few cents at most. Clean up at the end.

### Step 9: Set lab variables

```bash
export AWS_PROFILE=sandbox-lab        # your sandbox account's CLI profile
export AWS_REGION=us-east-2
export MY_EMAIL=you@example.com       # an inbox you can read
```

**The SES sandbox:** a new account's SES can send only **to verified addresses**, at 1 message per second. In this lab, `MY_EMAIL` is both the sender and the recipient, so verifying it once is enough.

### Step 10: Build the Lambda and deploy

```bash
(cd lambda && npm ci && npm run build)          # produces lambda/build/src

cat > infra/terraform.tfvars <<EOF
region       = "$AWS_REGION"
name         = "litellm-budget-webhook"
sender_email = "$MY_EMAIL"
cc_emails    = []
EOF

terraform -chdir=infra init
terraform -chdir=infra apply                    # review the plan, then type yes
export WEBHOOK_URL=$(terraform -chdir=infra output -raw webhook_url)
echo $WEBHOOK_URL
```

`WEBHOOK_URL` looks like `https://abc123.execute-api.us-east-2.amazonaws.com/v1/hooks/Xy7…` (40 characters). The last segment is the **secret**: treat the whole URL like a password.

What Terraform created (see `infra/main.tf`):

| Resource | Purpose |
|---|---|
| `aws_api_gateway_rest_api.webhook` + method, validator, integration | `POST /v1/hooks/<secret>`, which writes the body to SQS and returns `200` |
| `aws_iam_role.apigw_sqs` | Lets API Gateway call `sqs:SendMessage` on the events queue only |
| `aws_sqs_queue.events` / `.dlq` | Buffer, 5 delivery attempts, then the dead-letter queue (14 days) |
| `aws_lambda_function.mailer` + event source mapping | Polls the queue in batches of up to 10, max concurrency 2, reports partial failures |
| `aws_dynamodb_table.dedup` | One item per key, alert and budget, expiring after `dedup_ttl_hours` (24) |
| `aws_sesv2_email_identity.sender` | Your address as a verified SES sender |
| 4 CloudWatch alarms | API 5XX, queue backlog, Lambda errors, DLQ not empty |

### Step 11: Verify your email address with SES

AWS has emailed `MY_EMAIL` a message titled *Amazon Web Services – Email Address Verification Request*. Click the link, then check:

```bash
aws sesv2 get-email-identity --email-identity "$MY_EMAIL" \
  --query '{verified: VerifiedForSendingStatus}' --output text
```

**✅ Checkpoint 7:** prints `True`.

### Step 12: Smoke-test the pipeline without LiteLLM

In a second terminal, follow the mailer's logs:

```bash
aws logs tail /aws/lambda/litellm-budget-webhook --follow --format short
```

POST a captured soft-budget webhook, with your address as the owner:

```bash
USER_EMAIL=$MY_EMAIL scripts/send-test-webhook.sh "$WEBHOOK_URL"
```

**✅ Checkpoint 8:**
- The command prints `{"accepted": true}` and `HTTP 200`.
- Within a few seconds, the log shows `{"msg":"email sent","kind":"soft_budget","keyAlias":"alice-dev",…}`.
- Your inbox has *alice-dev passed its soft budget of $0.50* (check spam).

Now send **the same** webhook again, which is what a second LiteLLM replica would do:

```bash
USER_EMAIL=$MY_EMAIL scripts/send-test-webhook.sh "$WEBHOOK_URL"
```

**✅ Checkpoint 9:** `HTTP 200` again, but the log says `{"msg":"duplicate, skipped",…}` and no second email arrives. Look at the claim that blocked it:

```bash
aws dynamodb scan --table-name litellm-budget-webhook-dedup \
  --query 'Items[].{pk: pk.S, expires_at: expires_at.N}' --output table
```

The item is `<hashed token>#soft_budget#0.5`, with an expiry 24 h from now.

Try the gate's two other answers:

```bash
curl -s -w '\nHTTP %{http_code}\n' -X POST "${WEBHOOK_URL%/*}/wrong-secret" \
  -H 'Content-type: application/json' -d '{}'
# → {"message":"Missing Authentication Token"}  HTTP 403   (no such path)

curl -s -w '\nHTTP %{http_code}\n' -X POST "$WEBHOOK_URL" \
  -H 'Content-type: application/json' -d '{"hello":"world"}'
# → {"message": "Invalid request body"}  HTTP 400   (validator: no event/spend)
```

Neither request reached SQS or the Lambda.

### Step 13: Point LiteLLM at API Gateway

Give the local proxy the real URL. Compose reads `local/.env` automatically, and that file is git-ignored:

```bash
echo "WEBHOOK_URL=$WEBHOOK_URL" > local/.env
docker compose -f local/compose.yaml up -d litellm      # recreates the container with the new URL
until curl -sf localhost:4000/health/liveliness >/dev/null; do sleep 2; done
docker compose -f local/compose.yaml exec litellm printenv WEBHOOK_URL
```

Create a user with **your** address, and a fresh key:

```bash
curl -s $LITELLM_URL/user/new -H "$MASTER" -H "Content-Type: application/json" \
  -d "{\"user_id\":\"me\",\"user_email\":\"$MY_EMAIL\"}" >/dev/null
export MYKEY=$(curl -s $LITELLM_URL/key/generate -H "$MASTER" -H "Content-Type: application/json" \
  -d '{"user_id":"me","key_alias":"me-dev","max_budget":1.00,"soft_budget":0.50}' |
  python3 -c 'import sys, json; print(json.load(sys.stdin)["key"])')

scripts/spend.sh $MYKEY 20 1       # → soft budget email
```

**✅ Checkpoint 10:** an email titled *me-dev passed its soft budget of $0.50*. The Lambda log may also show `ignored` lines with `"reason":"projected-limit forecast"`. Those are the forecasts from Step 5, dropped as designed.

Now repeat Step 7's restart while the key is over its soft budget, but not yet blocked:

```bash
docker compose -f local/compose.yaml restart litellm
until curl -sf localhost:4000/health/liveliness >/dev/null; do sleep 2; done
scripts/spend.sh $MYKEY 2 8
```

**✅ Checkpoint 11:** LiteLLM re-sends `soft_budget_crossed`, and the Lambda logs `duplicate, skipped`. **No** second email arrives.

Finish the budget:

```bash
scripts/spend.sh $MYKEY 20 2       # → 85% email, then requests start failing (422)
```

**✅ Checkpoint 12:** an email titled *me-dev has used 86% of its budget* (the exact percentage may differ by one or two).

**Optional, the 100% email:** create a key **without** `soft_budget`, as in Step 6, and run `scripts/spend.sh <key> 45 1.5`. You get the 85% email, then *… has exhausted its budget*.

### Step 14 (optional): Watch a failure land in the DLQ

The SES sandbox rejects unverified recipients, so a webhook for a made-up owner is a real failure:

```bash
TOKEN=dlq-drill-$RANDOM scripts/send-test-webhook.sh "$WEBHOOK_URL"   # owner alice@example.com: unverified
```

The log shows `{"msg":"failed",…,"error":"MessageRejected: Email address is not verified…"}`. Lambda reports that record as failed, so SQS redelivers it after the 180 s visibility timeout. Each attempt releases its dedup claim first, so the next one can retry. After **5** attempts, about 15 minutes later, the message moves to the DLQ:

```bash
aws sqs get-queue-attributes --queue-url $(terraform -chdir=infra output -raw dlq_url) \
  --attribute-names ApproximateNumberOfMessages --output text
```

**✅ Checkpoint 13:**
- The DLQ shows `1`.
- In the CloudWatch console, `litellm-budget-webhook-dlq-not-empty` is `In alarm`, and usually `litellm-budget-webhook-queue-backlog` too.

`litellm-budget-webhook-errors` stays `OK`. The function didn't crash: it *reported* the failed record, which Lambda doesn't count as an error. That alarm covers crashes, timeouts and init failures. Per-message failures show up as backlog and DLQ depth.

After fixing a real cause (here, it would be verifying the address), replay the DLQ back into the events queue:

```bash
aws sqs start-message-move-task --source-arn $(aws sqs get-queue-attributes \
  --queue-url $(terraform -chdir=infra output -raw dlq_url) --attribute-names QueueArn \
  --query Attributes.QueueArn --output text)
```

### Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| No webhook at all in Part 1 | No request after the crossing; zero-cost model; `alert_types` missing `budget_alerts` | Run `scripts/spend.sh $KEY 2 6`. Check `local/config.yaml` |
| LiteLLM log: `Missing webhook_url from environment` | `WEBHOOK_URL` not set in the container | `docker compose -f local/compose.yaml exec litellm printenv WEBHOOK_URL` |
| Alerts have `"user_email": null` | Key has no `user_id`, or the user has no `user_email` | Create the user with `/user/new` and `user_email`, then the key with that `user_id` |
| `HTTP 403 Missing Authentication Token` | Wrong path or secret, or the stage is missing from the URL | Use `terraform -chdir=infra output -raw webhook_url` exactly |
| `HTTP 403 … not authorized to access this resource` | `allowed_source_cidrs` is set and the caller's IP isn't in it | Add the IP, or empty the list, then `apply` |
| `HTTP 400 Invalid request body` | Body isn't a LiteLLM event (`event` and `spend` required) | Send a fixture with `scripts/send-test-webhook.sh` |
| `HTTP 500 {"accepted":false}` | API Gateway couldn't write to SQS | Check `aws_iam_role_policy.apigw_sqs`. Re-run `terraform apply` |
| `HTTP 200` but no Lambda log | Event source mapping disabled or still creating | `aws lambda list-event-source-mappings --function-name litellm-budget-webhook` should show `State: Enabled` |
| `MessageRejected: Email address is not verified` | SES sandbox, recipient not verified | Use `USER_EMAIL=$MY_EMAIL`, verify the recipient, or request SES production access |
| `AccessDenied … ses:SendEmail` | `sender_email` differs from the `From` the Lambda uses, or the identity isn't verified | Checkpoint 7. Keep `sender_email` and the identity identical |
| Log says `duplicate, skipped` on the first try | You already sent that key, alert and budget within 24 h | Use `TOKEN=test-$RANDOM`, or delete the item from the dedup table |
| Log says `ignored … projected-limit forecast` | Working as designed | See Step 5 |
| Email in spam | New sender address with no domain authentication | Expected in the lab. In production, use a domain identity with DKIM |

### Clean up

```bash
terraform -chdir=infra destroy                  # API Gateway, SQS, Lambda, DynamoDB, SES identity, IAM, alarms
docker compose -f local/compose.yaml down -v    # LiteLLM, Postgres (and its data), echo server
rm -f local/.env infra/terraform.tfvars
```

Everything in Part 2 was created by Terraform, so `destroy` removes it all. Nothing was created by hand.

---

## Part 3: Take it to production

1. **Run LiteLLM's config in your real deployment.** Add `alerting: ["webhook"]` and `alert_types: ["budget_alerts"]` to `general_settings`. Inject `WEBHOOK_URL` from Secrets Manager into the ECS task or pod. Drop the two "lab only" settings, which speed up alerts at the cost of database load.
2. **Lock down the endpoint:**
   - Set `allowed_source_cidrs` to the NAT gateway EIPs that LiteLLM's tasks leave from.
   - For a private path, change the API to `PRIVATE`, with an `execute-api` VPC endpoint in LiteLLM's VPC.
   - Rotate the secret with `terraform apply -replace=random_password.path_secret`, then update `WEBHOOK_URL`.
3. **Set up SES properly.** Verify a sending domain with DKIM, publish DMARC, and request production access. Add a configuration set for bounces and complaints. Update `sender_email`, and set `create_sender_identity = false` if the domain identity is managed elsewhere.
4. **Wire up the alarms.** Set `alarm_sns_topic_arn` to an on-call topic.
5. **Give multi-replica LiteLLM a Redis.** It shares LiteLLM's alert cache and reduces duplicate webhooks. DynamoDB still guarantees one email.
6. **Align the windows with budget resets.** If keys use `budget_duration` shorter than a day, lower both `budget_alert_ttl` and `dedup_ttl_hours` to match, so each period can alert again.
7. **Set soft budgets by convention.** For example, have whatever creates keys set `soft_budget = 0.5 × max_budget`, so every key gets the early warning.
8. **Pin the LiteLLM version.** The webhook payload is public, but the event names and their dedup behaviour (Steps 5–7) are implementation details. Re-run Part 1 after upgrading, and refresh the fixtures if anything changes.

---

## What you learned

- How LiteLLM's **soft budget** and **webhook alerting** work: which events fire, when, with what payload, and how LiteLLM deduplicates them, including its quirks.
- The **storage-first webhook** pattern: API Gateway writes straight to SQS, so the sender never waits on your code.
- **Idempotent consumers:** a DynamoDB conditional write turns at-least-once delivery from several senders into one email.
- **Partial batch failures** with SQS and Lambda (`ReportBatchItemFailures`), retries with a visibility timeout, and dead-letter queues with redrive.
- Securing a webhook when the sender **can't authenticate**: a secret path, an IP allowlist, request validation and throttling.
- SES sandbox rules, and least-privilege sending (`ses:FromAddress`).
