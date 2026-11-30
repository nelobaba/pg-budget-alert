# LiteLLM Budget Alerting — Detailed Architecture

Source: *budget-alert-implementation.md §4 "Proposed architecture"* (digital-core / rampup).

AWS diagram: [`budget-alert-aws.drawio`](budget-alert-aws.drawio) (editable) · [`budget-alert-aws.png`](budget-alert-aws.png) (rendered)

![AWS architecture](budget-alert-aws.png)

> **Legend.** Components drawn with solid lines are in the original diagram: EventBridge, Lambda, the two DynamoDB tables, the LiteLLM `/key/info` call, SES, and Secrets Manager (named in the caption). Dashed components are recommended additions for production: KMS, IAM, DLQ, CloudWatch alarms, and SNS. Items marked *(assumed)* are inferred because the source doesn't specify them, so confirm them against the implementation doc.

---

## 1. Purpose

Warn LiteLLM virtual-key owners by email as their spend approaches or exceeds the key's budget. Send **one email per threshold per budget period**, with no spam on every run.

## 2. Components

| # | Component | AWS service | Responsibility | Key configuration |
|---|-----------|-------------|----------------|-------------------|
| 1 | Scheduler | **EventBridge Scheduler** | Triggers the monitor on a fixed cadence | `rate(10 minutes)` (5–15 min range), flexible window OFF, retry policy (2 attempts / 1 h max age), DLQ = SQS |
| 2 | Budget monitor | **AWS Lambda** (TypeScript, Node.js 22.x, arm64) | Orchestrates read → evaluate → notify → persist | Reserved concurrency **1** (no overlapping runs), timeout 60–120 s, 256 MB, env vars for table names / thresholds / sender |
| 3 | Credential store | **AWS Secrets Manager** | Holds the *privileged* LiteLLM key (master / admin key) used to call `/key/info` | KMS CMK encryption. Cached in Lambda memory across warm invocations. Rotation optional |
| 4 | Claims table | **DynamoDB** `claims` | Source of truth for *which keys to monitor* and *who to notify* | Read-only for this Lambda. On-demand capacity |
| 5 | Alert-state table | **DynamoDB** `alert-state` | Remembers the highest threshold already notified per key per budget period, so alerts aren't repeated | Conditional writes, TTL, PITR |
| 6 | Spend source | **LiteLLM Proxy** `GET /key/info` | Returns live `spend`, `max_budget`, `budget_duration`, `budget_reset_at` | HTTPS. `Authorization: Bearer <privileged key>` |
| 7 | Notifier | **Amazon SES (v2)** | Sends the alert email to the key owner (and optionally a team DL) | Verified domain (DKIM/SPF/DMARC), production access, configuration set for bounces/complaints |
| 8 | Observability *(recommended)* | **CloudWatch** Logs + EMF metrics + Alarms → **SNS** | Run health, alerts sent, LiteLLM errors | Alarms on Lambda `Errors`, DLQ depth, a missing `RunCompleted` metric (heartbeat) |
| 9 | Failure capture *(recommended)* | **SQS** DLQ | Captures scheduler invocations that failed delivery or retries | 14-day retention, alarm on depth > 0 |

## 3. Logical architecture

```mermaid
flowchart TB
    subgraph AWS["AWS account (digital-core)"]
        direction TB
        EB["⏰ EventBridge Scheduler<br/>rate(5–15 min)"]
        L["λ Budget-monitor Lambda<br/>TypeScript / Node.js"]
        SM[("🔐 Secrets Manager<br/>privileged LiteLLM key")]
        C[("DynamoDB<br/>claims")]
        S[("DynamoDB<br/>alert-state")]
        SES["✉️ Amazon SES"]
        CW["📈 CloudWatch<br/>logs · metrics · alarms"]
        DLQ["SQS DLQ"]
    end
    LL["LiteLLM Proxy<br/>GET /key/info"]
    U["👥 Key owners"]

    EB -- "1 · invoke (async)" --> L
    EB -. "failed invocations" .-> DLQ
    L -- "2 · GetSecretValue" --> SM
    L -- "3 · read claims" --> C
    L -- "4 · read key spend + budget" --> LL
    L -- "5 · read / 7 · write alert state" --> S
    L -- "6 · send notification" --> SES
    SES --> U
    L -. "8 · logs / EMF metrics" .-> CW
    DLQ -. "depth alarm" .-> CW
```

## 4. Runtime sequence (one scheduled run)

```mermaid
sequenceDiagram
    autonumber
    participant EB as EventBridge Scheduler
    participant L as Budget-monitor Lambda
    participant SM as Secrets Manager
    participant C as DynamoDB claims
    participant LL as LiteLLM /key/info
    participant S as DynamoDB alert-state
    participant SES as Amazon SES
    participant CW as CloudWatch

    EB->>L: Invoke (async, every 5–15 min)
    alt cold start / cache expired
        L->>SM: GetSecretValue(litellm/privileged-key)
        SM-->>L: key (cached in memory, ~15 min TTL)
    end
    L->>C: Scan / Query active claims
    C-->>L: [{keyId, ownerEmail, team, ...}]
    loop each claimed key (bounded concurrency, e.g. 5)
        L->>LL: GET /key/info?key={keyId}  (Bearer privileged key)
        LL-->>L: {spend, max_budget, budget_reset_at, ...}
        Note over L: pct = spend / max_budget<br/>threshold = highest of [50, 80, 90, 100] ≤ pct
        L->>S: GetItem(keyId, period = budget_reset_at)
        S-->>L: lastThresholdNotified (or none)
        alt threshold > lastThresholdNotified
            L->>S: UpdateItem SET last = :t<br/>IF attribute_not_exists OR last < :t
            S-->>L: OK (this run owns the alert)
            L->>SES: SendEmail(owner, "Key X at 80% of budget")
            SES-->>L: MessageId
        else already notified / below 1st threshold / no budget
            Note over L: skip
        end
    end
    L->>CW: EMF: KeysChecked, AlertsSent, LiteLLMErrors, RunCompleted
```

**Ordering note.** The sequence writes state *before* the email, so a duplicate email is impossible. If SES then fails, roll the state back (or store `status=PENDING` and retry it on the next run). This is the at-most-once option. If missing an alert is worse than a duplicate, send first and write after, which gives at-least-once delivery. Pick one and document it.

## 5. Alert state machine (per key, per budget period)

```mermaid
stateDiagram-v2
    [*] --> OK
    OK --> Warn50: spend ≥ 50%
    Warn50 --> Warn80: spend ≥ 80%
    Warn80 --> Warn90: spend ≥ 90%
    Warn90 --> Exceeded: spend ≥ 100%
    OK --> Warn80: jump (email only highest)
    OK --> Exceeded: jump
    Warn50 --> Exceeded: jump
    Warn50 --> OK: budget_reset_at changes (new period)
    Warn80 --> OK: new period
    Warn90 --> OK: new period
    Exceeded --> OK: new period
```

*(Thresholds assumed. Make them configurable via env var or a per-claim override.)* A period reset is detected because the state item is keyed on `budget_reset_at`. A new period means a new item, and old items expire by TTL.

## 6. Data model

### `claims` *(assumed shape, owned by the existing claims process)*

| Attribute | Type | Notes |
|-----------|------|-------|
| `pk` | S | `KEY#<keyId or token hash>`. **Never store the raw sk- key.** |
| `ownerEmail` | S | Recipient |
| `team` / `ccEmails` | S / SS | Optional extra recipients |
| `status` | S | `ACTIVE` / `REVOKED`. Monitor only `ACTIVE` (GSI on `status` avoids a full Scan) |

### `alert-state` *(new)*

| Attribute | Type | Notes |
|-----------|------|-------|
| `pk` | S | `KEY#<keyId>` |
| `sk` | S | `PERIOD#<budget_reset_at ISO>` (or `PERIOD#NONE` when there's no reset) |
| `lastThresholdNotified` | N | 50 / 80 / 90 / 100 |
| `lastSpend` / `maxBudget` | N | Snapshot for audit/debug |
| `lastNotifiedAt` | S | ISO timestamp |
| `sesMessageId` | S | Trace an email back to SES events |
| `expiresAt` | N | TTL = period end + 30 days |

Conditional update used for dedup:

```text
UpdateExpression:    SET lastThresholdNotified = :t, lastNotifiedAt = :now, ...
ConditionExpression: attribute_not_exists(lastThresholdNotified) OR lastThresholdNotified < :t
```

## 7. Security

- **Privileged credential.** The LiteLLM key that can read *any* key's info sits only in Secrets Manager, encrypted with a CMK. It's fetched at runtime, never placed in env vars or logs, and redacted in error output.
- **IAM (least privilege) for the Lambda role:**

```json
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": "secretsmanager:GetSecretValue",
      "Resource": "arn:aws:secretsmanager:<region>:<acct>:secret:litellm/budget-monitor-*" },
    { "Effect": "Allow", "Action": "kms:Decrypt",
      "Resource": "<cmk-arn>",
      "Condition": { "StringEquals": { "kms:ViaService": "secretsmanager.<region>.amazonaws.com" } } },
    { "Effect": "Allow", "Action": ["dynamodb:Scan", "dynamodb:Query", "dynamodb:GetItem"],
      "Resource": ["<claims-table-arn>", "<claims-table-arn>/index/*"] },
    { "Effect": "Allow", "Action": ["dynamodb:GetItem", "dynamodb:UpdateItem"],
      "Resource": "<alert-state-table-arn>" },
    { "Effect": "Allow", "Action": "ses:SendEmail",
      "Resource": ["<ses-identity-arn>", "<ses-configuration-set-arn>"],
      "Condition": { "StringEquals": { "ses:FromAddress": "llm-budget-alerts@<domain>" } } }
  ]
}
```

  Add the `AWSLambdaBasicExecutionRole` managed policy for logs.
- **Network.** If LiteLLM is internal (for example ECS/EKS behind an internal ALB), attach the Lambda to that VPC's private subnets. Reach AWS APIs through VPC endpoints (Secrets Manager, DynamoDB gateway, SES/`email-smtp` or `email`, CloudWatch Logs), or through a NAT gateway if needed. If LiteLLM is public, keep the Lambda out of a VPC and enforce TLS.
- **Email hygiene.** Use a dedicated sender subdomain with DKIM, SPF and DMARC. Send SES bounce and complaint events from the configuration set to SNS/CloudWatch.

## 8. Reliability & scaling

| Concern | Mitigation |
|---------|-----------|
| Overlapping runs | Reserved concurrency = 1. The conditional write makes duplicates harmless anyway |
| LiteLLM slow / down | Per-request timeout (≈5 s), retry with jittered backoff, bounded parallelism (p-limit 5–10). A failure on one key is logged and counted, and the run continues |
| Many keys | Each run handles about N keys × ~100 ms. Past roughly 1–2k keys, either use a bulk endpoint (`/key/list` with spend, if available) or fan out with Scheduler → Lambda → SQS → worker Lambda |
| Silent failure | Heartbeat alarm: `RunCompleted` metric missing for 3 periods triggers SNS to on-call |
| Cost | Pennies/month: about 4.3k invocations/mo at 10 min, on-demand DynamoDB, SES at $0.10 per 1k emails |

## 9. Deployment (IaC sketch)

All resources in one stack (CDK TypeScript fits the Lambda's language):

```text
BudgetAlertStack
├── Secret            litellm/budget-monitor-key   (value set out-of-band)
├── Table             alert-state  (pk, sk, TTL=expiresAt, PITR, SSE-KMS)
├── (import) Table    claims
├── NodejsFunction    budget-monitor  (arm64, node22, reservedConcurrency=1)
├── Queue             budget-monitor-dlq
├── Schedule          rate(10 minutes) → budget-monitor, DLQ, retry policy
├── SES               EmailIdentity(domain) + ConfigurationSet
└── Alarms            Errors>0, DLQDepth>0, RunCompleted missing → SNS ops topic
```

## 10. Open questions to confirm

1. What are the claims table schema, and the identifier stored for each key (raw key, token hash, or alias)?
2. Where is LiteLLM hosted: in the same VPC, another account, or public? This decides whether the Lambda needs a VPC.
3. Which thresholds should trigger alerts, and should each claim be able to override them?
4. Are recipients just the owner, or owner + team lead + DL?
5. Which delivery guarantee do you want: at-most-once or at-least-once (see §4)?
6. Should an "exceeded" alert also go to Slack/Teams (through SNS → Chatbot)?
