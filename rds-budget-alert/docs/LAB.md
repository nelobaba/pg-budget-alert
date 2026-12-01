# Lab: Build a PostgreSQL Budget Alert for LiteLLM

**Goal:** when a LiteLLM virtual key's spend reaches **50%, 75% or 90% of its `max_budget`**, PostgreSQL detects it and invokes a Lambda. The Lambda logs the alert email it *would* send. Real email through SES comes later (see [Part 3](#part-3-next-step-send-real-email-with-ses)).

| | |
|---|---|
| **Time** | Part 1: about 60 min (local, free). Part 2: about 60 min (AWS, a few cents) |
| **You will build** | A spend trigger, an outbox table, a dispatcher, a pg_cron schedule, and a Lambda |
| **Architecture** | [`ARCHITECTURE.md`](ARCHITECTURE.md). Keep the diagram open while you work |

![Architecture](architecture.png)

> In this lab, steps ⑦–⑧ of the diagram (Lambda → SES → inbox) are replaced by a **console log** in CloudWatch Logs.

---

## Prerequisites

| Tool | Check | Used in |
|---|---|---|
| Docker | `docker info` | Part 1 |
| `psql` 14+ | `psql --version` | Parts 1 and 2 |
| Node.js 22 + npm | `node --version` | Parts 1 and 2 |
| AWS CLI v2, credentials for a **sandbox** account | `aws sts get-caller-identity` | Part 2 |
| Terraform ≥ 1.5 | `terraform version` | Part 2 |

Run all commands from the project root. Blocks marked `bash` are commands to run; `sql`, `ts` and `hcl` blocks are excerpts from the repo for reading, unless a step says otherwise.

```bash
cd rds-budget-alert
```

Repository map for this lab:

```
sql/001_outbox_and_trigger.sql   ← Parts 1 and 2: detection
sql/002_dispatcher.sql           ← Parts 1 and 2: outbox → Lambda
sql/000_extensions.sql, 003_schedule.sql  ← Part 2 only (RDS features)
lambda/src/alert.ts              ← the log-only "mailer"
test/sql/litellm_stub.sql        ← the two LiteLLM tables the trigger needs
test/sql/aws_stub.sql            ← fake aws_lambda extension for local use
infra/                           ← Terraform for Part 2
```

---

## Part 1: Build it locally

This part runs on plain PostgreSQL, where the `aws_lambda` extension isn't available. In its place you use a **stub** with the same function signature that records each call in a table.

### Step 1: Start PostgreSQL

```bash
docker run -d --name budget-lab -e POSTGRES_PASSWORD=lab -p 5433:5432 postgres:16

export PGHOST=localhost PGPORT=5433 PGUSER=postgres PGPASSWORD=lab
until pg_isready -q; do sleep 1; done
createdb litellm
export PGDATABASE=litellm
```

> Port 5433 avoids clashing with any local PostgreSQL. The `PG*` variables let you omit connection flags from every later `psql` command.

### Step 2: Create the LiteLLM tables and a test key

LiteLLM keeps keys in `"LiteLLM_VerificationToken"` and users in `"LiteLLM_UserTable"`. The stub creates only the columns this lab uses, with the same names and types that LiteLLM's Prisma schema generates.

```bash
psql -f test/sql/litellm_stub.sql

psql <<'SQL'
INSERT INTO "LiteLLM_UserTable" VALUES ('alice', 'alice@example.com');

INSERT INTO "LiteLLM_VerificationToken"
  (token, key_alias, user_id, max_budget, budget_duration, budget_reset_at)
VALUES
  ('hash-alice', 'alice-dev', 'alice', 100, '30d', '2026-12-31 00:00:00');
SQL
```

The key `alice-dev` has a **$100 budget**, so alerts should fire at **$50, $75 and $90**.

> **Why double quotes?** Prisma creates mixed-case table names, so they must be quoted in SQL: `"LiteLLM_VerificationToken"`.

### Step 3: Build the outbox and the trigger

Open `sql/001_outbox_and_trigger.sql` and read it before applying it. It does four things:

1. **`budget_alerts` schema.** It keeps your objects away from the `public` schema, which LiteLLM's migrations manage.
2. **`budget_alerts.settings`.** A one-row config table. `thresholds = '{50,75,90}'` sets the alert levels as percentages of `max_budget`.
3. **`budget_alerts.outbox`.** One row per threshold crossed. Its key line (excerpt, for reading only):

   ```sql
   CONSTRAINT outbox_once_per_period UNIQUE (token, threshold_pct, period_key)
   ```

   The constraint means each threshold fires once per key, per budget period. `period_key` is the key's `budget_reset_at`.
4. **The trigger.** It walks the thresholds from **lowest to highest** and applies this condition to each (excerpt, for reading only):

   ```sql
   IF NEW.spend >= v_limit
      AND (COALESCE(OLD.spend, 0) < v_limit OR OLD.max_budget IS DISTINCT FROM NEW.max_budget)
   ```

   - It fires only on the update that **crosses** a threshold, or when `max_budget` changes.
   - Every threshold crossed gets its own row and its own alert. One write that jumps past 50, 75 and 90 produces three alerts, queued in that order.
   - The whole body is wrapped in `EXCEPTION WHEN OTHERS … RAISE WARNING`, so a bug in alerting can never fail LiteLLM's spend write.

Apply it:

```bash
psql -f sql/001_outbox_and_trigger.sql
```

**✅ Checkpoint 1:**

```bash
psql -c '\dt budget_alerts.*' \
     -c "SELECT tgname FROM pg_trigger WHERE tgname = 'key_spend_budget_alert';" \
     -c "SELECT thresholds FROM budget_alerts.settings;"
```

```
    Schema     |   Name   | Type  |  Owner
---------------+----------+-------+----------
 budget_alerts | outbox   | table | postgres
 budget_alerts | settings | table | postgres

         tgname
------------------------
 key_spend_budget_alert

 thresholds
------------
 {50,75,90}
```

(The `NOTICE: index "outbox_pending" does not exist, skipping` and `NOTICE: trigger ... does not exist, skipping` messages during apply are expected. The script drops these objects before re-creating them so it's safe to re-run. On a re-run you'll also see `... already exists, skipping` notices.)

> **Changing the thresholds:** run `UPDATE budget_alerts.settings SET thresholds = '{…}';`. It takes effect on the next spend write. Re-running `001` never overwrites an existing settings row, so a database that was installed with other thresholds keeps them.

### Step 4: Simulate LiteLLM's spend writes (50%)

LiteLLM writes spend with `UPDATE` statements. You'll do the same, then watch the outbox. Save the query in a shell variable:

```bash
export OUTBOX="SELECT id, key_alias, user_email, threshold_pct, spend, dispatched_at IS NOT NULL AS sent FROM budget_alerts.outbox ORDER BY id;"
```

**4a. Below every threshold ($30 of $100):**

```bash
psql -c "UPDATE \"LiteLLM_VerificationToken\" SET spend = 30 WHERE key_alias = 'alice-dev';" -c "$OUTBOX"
```

```
 id | key_alias | user_email | threshold_pct | spend | sent
----+-----------+------------+---------------+-------+------
(0 rows)
```

**4b. Crossing 50% ($55):**

```bash
psql -c "UPDATE \"LiteLLM_VerificationToken\" SET spend = 55 WHERE key_alias = 'alice-dev';" -c "$OUTBOX"
```

```
 id | key_alias |    user_email     | threshold_pct | spend | sent
----+-----------+-------------------+---------------+-------+------
  1 | alice-dev | alice@example.com |            50 |    55 | f
```

The trigger looked up Alice's email from `"LiteLLM_UserTable"`. `sent` is `f` because nothing has dispatched this row yet.

**4c. More spend, still below 75% ($70, then $71):**

```bash
psql -c "UPDATE \"LiteLLM_VerificationToken\" SET spend = 70 WHERE key_alias = 'alice-dev';" \
     -c "UPDATE \"LiteLLM_VerificationToken\" SET spend = spend + 1 WHERE key_alias = 'alice-dev';" \
     -c "SELECT count(*) FROM budget_alerts.outbox;"
```

```
 count
-------
     1
```

**✅ Checkpoint 2:** the count is still one row. Dedup works, and no alert fires between thresholds.

### Step 5: Build the dispatcher with a stubbed `aws_lambda`

On RDS, `aws_lambda.invoke()` calls Lambda. Locally, `test/sql/aws_stub.sql` provides a function with the same signature. It records each call in `aws_lambda.invocations` and returns HTTP `202`, which is what an async (`'Event'`) invoke returns.

```bash
psql -f test/sql/aws_stub.sql
psql -v lambda_arn=arn:aws:lambda:us-east-1:111122223333:function:budget-alert-mailer \
     -f sql/002_dispatcher.sql
```

Read `sql/002_dispatcher.sql`. `budget_alerts.dispatch()` does the following:

- selects rows that are pending (`dispatched_at IS NULL`)
- locks them with **`FOR UPDATE SKIP LOCKED`**, so two overlapping runs never send the same row
- calls `aws_lambda.invoke(fn, budget_alerts.payload(r), 'Event')`
- on `202`, sets `dispatched_at`
- on any error, increments `attempts` and stores `last_error`. The row stays pending for the next run.

Run it by hand (pg_cron will do this every 30 s in Part 2):

```bash
psql -c "SELECT budget_alerts.dispatch();" \
     -c "SELECT id, invocation_type, payload FROM aws_lambda.invocations;" \
     -c "$OUTBOX"
```

```
 dispatch
----------
        1

 id | invocation_type | payload
----+-----------------+------------------------------------------------------------------------------
  1 | Event           | {"outbox_id" : 1, "key_alias" : "alice-dev", "user_id" : "alice", "user_email" : "alice@example.com", "threshold_pct" : 50, "spend" : 55, "max_budget" : 100, "period_key" : "2026-12-31 00:00:00"}

 id | key_alias |    user_email     | threshold_pct | spend | sent
----+-----------+-------------------+---------------+-------+------
  1 | alice-dev | alice@example.com |            50 |    55 | t
```

Run `SELECT budget_alerts.dispatch();` again. It returns `0`, because nothing is pending.

**✅ Checkpoint 3:** one invocation of type `Event`, with a payload that contains the email, threshold and amounts but **not** the key hash.

### Step 6: Run the Lambda locally on that payload

The Lambda (`lambda/src/alert.ts`) validates the payload, picks the recipients (the owner, plus `CC_EMAILS`), renders the email, and **logs it**. The threshold comes from the payload, so the Lambda needs no change for 75% or 90%.

This is the line that does the logging. It's an excerpt from `alert.ts` for reading; **don't paste it into your terminal**:

```ts
log(JSON.stringify({ msg: "budget alert (log-only, no email sent)", outboxId, thresholdPct, to, cc, subject, text }));
```

Now run these two commands. The first builds the Lambda and runs its unit tests; the second feeds it the payload that PostgreSQL produced:

```bash
(cd lambda && npm ci && npm test)

PAYLOAD=$(psql -tAc "SELECT payload FROM aws_lambda.invocations ORDER BY id DESC LIMIT 1")
(cd lambda && CC_EMAILS=lead@example.com \
  node -e 'require("./build/src/handler").handler(JSON.parse(process.argv[1]))' "$PAYLOAD")
```

```json
{"msg":"budget alert (log-only, no email sent)","outboxId":1,"thresholdPct":50,"to":["alice@example.com"],"cc":["lead@example.com"],"subject":"alice-dev has used 50% of its budget","text":"alice-dev has spent $55.00 of its $100.00 budget (50% threshold reached). $45.00 remains. The budget resets at 2026-12-31 00:00:00 UTC. Requests are rejected once the budget is exhausted."}
```

**✅ Checkpoint 4:** the whole pipeline works end to end on your laptop.

### Step 7: Step through 75% and 90%

Spend grows gradually in normal use, so each threshold is crossed by a separate write and gets its own alert:

```bash
psql -c "UPDATE \"LiteLLM_VerificationToken\" SET spend = 76 WHERE key_alias = 'alice-dev';" \
     -c "UPDATE \"LiteLLM_VerificationToken\" SET spend = 91 WHERE key_alias = 'alice-dev';" \
     -c "$OUTBOX"
```

```
 id | key_alias |    user_email     | threshold_pct | spend | sent
----+-----------+-------------------+---------------+-------+------
  1 | alice-dev | alice@example.com |            50 |    55 | t
  2 | alice-dev | alice@example.com |            75 |    76 | f
  3 | alice-dev | alice@example.com |            90 |    91 | f
```

Dispatch them and see what the Lambda received:

```bash
psql -c "SELECT budget_alerts.dispatch();" \
     -c "SELECT id, payload->>'threshold_pct' AS pct, payload->>'spend' AS spend FROM aws_lambda.invocations ORDER BY id;"
```

```
 dispatch
----------
        2

 id | pct | spend
----+-----+-------
  1 | 50  | 55
  2 | 75  | 76
  3 | 90  | 91
```

Run the Lambda on the latest payload (the 90% one):

```bash
PAYLOAD=$(psql -tAc "SELECT payload FROM aws_lambda.invocations ORDER BY id DESC LIMIT 1")
(cd lambda && node -e 'require("./build/src/handler").handler(JSON.parse(process.argv[1]))' "$PAYLOAD")
```

```json
{"msg":"budget alert (log-only, no email sent)","outboxId":3,"thresholdPct":90,"to":["alice@example.com"],"cc":[],"subject":"alice-dev has used 90% of its budget","text":"alice-dev has spent $91.00 of its $100.00 budget (90% threshold reached). $9.00 remains. The budget resets at 2026-12-31 00:00:00 UTC. Requests are rejected once the budget is exhausted."}
```

**✅ Checkpoint 5:** three alerts for three thresholds, each sent once.

### Step 8: One write jumps past several thresholds

LiteLLM batches spend, so a burst of expensive requests can move a key from below 50% to above 90% in a **single** write. Create a $10 key and jump it straight to $9.50 (95%):

```bash
psql -c "INSERT INTO \"LiteLLM_VerificationToken\" (token, key_alias, user_id, max_budget) VALUES ('hash-jump', 'jump-dev', 'alice', 10);" \
     -c "UPDATE \"LiteLLM_VerificationToken\" SET spend = 9.5 WHERE key_alias = 'jump-dev';" \
     -c "SELECT id, key_alias, threshold_pct, spend FROM budget_alerts.outbox WHERE key_alias = 'jump-dev' ORDER BY id;"
```

```
 id | key_alias | threshold_pct | spend
----+-----------+---------------+-------
  4 | jump-dev  |            50 |   9.5
  5 | jump-dev  |            75 |   9.5
  6 | jump-dev  |            90 |   9.5
```

One write produced three rows, lowest first. Dispatch them:

```bash
psql -c "SELECT budget_alerts.dispatch();" \
     -c "SELECT id, payload->>'key_alias' AS key_alias, payload->>'threshold_pct' AS pct FROM aws_lambda.invocations WHERE payload->>'key_alias' = 'jump-dev' ORDER BY id;"
```

```
 dispatch
----------
        3

 id | key_alias | pct
----+-----------+-----
  4 | jump-dev  | 50
  5 | jump-dev  | 75
  6 | jump-dev  | 90
```

Run the Lambda on each payload to see the three log lines:

```bash
psql -tAc "SELECT payload FROM aws_lambda.invocations WHERE payload->>'key_alias' = 'jump-dev' ORDER BY id" |
  while read -r P; do
    (cd lambda && node -e 'require("./build/src/handler").handler(JSON.parse(process.argv[1]))' "$P")
  done
```

```json
{"msg":"budget alert (log-only, no email sent)","outboxId":4,"thresholdPct":50,"to":["alice@example.com"],"cc":[],"subject":"jump-dev has used 50% of its budget","text":"jump-dev has spent $9.50 of its $10.00 budget (50% threshold reached). $0.50 remains. Requests are rejected once the budget is exhausted."}
{"msg":"budget alert (log-only, no email sent)","outboxId":5,"thresholdPct":75,"to":["alice@example.com"],"cc":[],"subject":"jump-dev has used 75% of its budget","text":"jump-dev has spent $9.50 of its $10.00 budget (75% threshold reached). $0.50 remains. Requests are rejected once the budget is exhausted."}
{"msg":"budget alert (log-only, no email sent)","outboxId":6,"thresholdPct":90,"to":["alice@example.com"],"cc":[],"subject":"jump-dev has used 90% of its budget","text":"jump-dev has spent $9.50 of its $10.00 budget (90% threshold reached). $0.50 remains. Requests are rejected once the budget is exhausted."}
```

**✅ Checkpoint 6:** one alert per threshold, sent in order 50 → 75 → 90, each exactly once. All three show the same current spend ($9.50), because they come from the same write.

### Step 9: Budget reset starts a new period

When a key's `budget_duration` elapses, LiteLLM's reset job sets `spend = 0` and moves `budget_reset_at` forward. Simulate that, then cross 50% again:

```bash
psql -c "UPDATE \"LiteLLM_VerificationToken\" SET spend = 0, budget_reset_at = '2027-01-30 00:00:00' WHERE key_alias = 'alice-dev';" \
     -c "UPDATE \"LiteLLM_VerificationToken\" SET spend = 51 WHERE key_alias = 'alice-dev';" \
     -c "SELECT id, threshold_pct, spend, period_key, dispatched_at IS NOT NULL AS sent FROM budget_alerts.outbox WHERE key_alias = 'alice-dev' ORDER BY id;"
```

```
 id | threshold_pct | spend |     period_key      | sent
----+---------------+-------+---------------------+------
  1 |            50 |    55 | 2026-12-31 00:00:00 | t
  2 |            75 |    76 | 2026-12-31 00:00:00 | t
  3 |            90 |    91 | 2026-12-31 00:00:00 | t
  7 |            50 |    51 | 2027-01-30 00:00:00 | f
```

The new `period_key` re-arms all three thresholds, with no cleanup logic needed. 75% and 90% will fire again in this period when spend reaches them.

### Step 10: Lambda outage, then retry

Make the stub fail the way a network error would, dispatch, and inspect the result. All commands run in a single `psql` session, so the `SET` applies:

```bash
psql -c "SET aws_stub.fail = 'on';" \
     -c "SELECT budget_alerts.dispatch();" \
     -c "SELECT id, threshold_pct, attempts, last_error FROM budget_alerts.outbox WHERE dispatched_at IS NULL;"
```

```
 dispatch
----------
        0

 id | threshold_pct | attempts |                 last_error
----+---------------+----------+--------------------------------------------
  7 |            50 |        1 | stub: could not connect to Lambda endpoint
```

"Restore the network" by running in a new session, where the stub works again:

```bash
psql -c "SELECT budget_alerts.dispatch();"     # → 1
```

**✅ Checkpoint 7:** a failed row stays pending and is retried. After `settings.max_attempts` (10) failed attempts it's parked for a human to inspect.

### Step 11 (optional): Experiment

- **Custom thresholds:** run `UPDATE budget_alerts.settings SET thresholds = '{80}';`. Then create a new $10 key and set its spend to $7, then $8. Only the 80% row appears. Restore the default afterwards with `'{50,75,90}'`.
- **Lowering the budget:** set a new key's spend to 40 with `max_budget = 100`, then change `max_budget` to 70. The 50% alert fires, because $40 ≥ $35, but 75% doesn't, because $40 < $52.50.
- **The safety net:** run `ALTER TABLE budget_alerts.outbox RENAME TO x;`, cross a threshold on a new key, and note the `WARNING`. The spend `UPDATE` still succeeds. Rename the table back afterwards.

### Step 12: Run the automated test suite

All of the above, plus edge cases, as one script against a throwaway database:

```bash
./test/sql/run.sh
```

The script needs a local PostgreSQL **server** install, not just the client tools. It finds Homebrew's `postgresql@*`, Linux `/usr/lib/postgresql/*` and Postgres.app automatically. If it reports `No PostgreSQL server found`, or `initdb` complains that `program "postgres" is needed`, you only have the client (e.g. Homebrew's `libpq`). Install a server (`brew install postgresql@16`) or point the script at one with `PG_BIN=/path/to/postgres/bin ./test/sql/run.sh`.

It runs 13 scenarios and should end with `ALL SQL TESTS PASSED`.

### Clean up Part 1

```bash
docker rm -f budget-lab
```

---

## Part 2: Run it on AWS (RDS → Lambda)

Now replace the stub with the real `aws_lambda` extension, and let **pg_cron** run the dispatcher.

> ⚠️ **Use a sandbox account.** This part creates a small VPC, a publicly reachable RDS instance (locked to your IP), a Lambda function, and IAM roles. The cost is about $0.02 per hour while it runs, so do the cleanup at the end. Don't run it against a production LiteLLM database until you've completed the lab.

### Step 13: Set lab variables

```bash
export AWS_PROFILE=sandbox-lab                  # your sandbox account's CLI profile
export AWS_REGION=us-east-2
export LAB=budget-lab
export DB_ID=$LAB-db
export DB_PASSWORD='Lab-ChangeMe-2026'          # lab only
# The IP your *PostgreSQL* traffic leaves from. Corporate networks often send
# different ports out through different public IPs, so don't use an HTTPS IP check.
export MY_IP="$(curl -4 -s http://portquiz.net:5432/ | grep -o 'Your IP: [0-9.]*' | awk '{print $3}')/32"
echo $MY_IP          # must be an x.x.x.x/32 address; if it's just "/32", see Troubleshooting
```

### Step 14: Create a parameter group with pg_cron

pg_cron must be loaded at server start, so it goes in `shared_preload_libraries`.

```bash
aws rds create-db-parameter-group \
  --db-parameter-group-name $LAB-pg16 \
  --db-parameter-group-family postgres16 \
  --description "budget alert lab"

aws rds modify-db-parameter-group \
  --db-parameter-group-name $LAB-pg16 \
  --parameters '[{"ParameterName":"shared_preload_libraries","ParameterValue":"pg_stat_statements,pg_cron","ApplyMethod":"pending-reboot"}]'
```

> In production you'd also set `rds.custom_dns_resolution = 1` if a private instance reaches Lambda through a VPC endpoint. This lab uses a public instance, which reaches Lambda over its security group's default allow-all egress (443).

### Step 15: Create the lab network and the RDS instance

#### 15a. A lab VPC with public subnets

The lab needs a **public** subnet: your laptop connects to RDS over the internet, and RDS reaches the Lambda API through it. Accounts managed by Control Tower usually have **no default VPC**, and their Control Tower VPC is private-only. So this step builds a small, dedicated VPC, which you delete at cleanup.

> Keep the double quotes around every `--tag-specifications` value. zsh treats unquoted `[...]` as a filename pattern and fails with `no matches found`.

```bash
VPC_ID=$(aws ec2 create-vpc --cidr-block 10.42.0.0/16 \
  --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=$LAB-vpc}]" \
  --query Vpc.VpcId --output text)
aws ec2 modify-vpc-attribute --vpc-id $VPC_ID --enable-dns-hostnames   # public RDS endpoints need DNS hostnames

IGW_ID=$(aws ec2 create-internet-gateway \
  --tag-specifications "ResourceType=internet-gateway,Tags=[{Key=Name,Value=$LAB-igw}]" \
  --query InternetGateway.InternetGatewayId --output text)
aws ec2 attach-internet-gateway --vpc-id $VPC_ID --internet-gateway-id $IGW_ID

RT_ID=$(aws ec2 create-route-table --vpc-id $VPC_ID \
  --tag-specifications "ResourceType=route-table,Tags=[{Key=Name,Value=$LAB-public}]" \
  --query RouteTable.RouteTableId --output text)
aws ec2 create-route --route-table-id $RT_ID --destination-cidr-block 0.0.0.0/0 --gateway-id $IGW_ID

# RDS requires a subnet group spanning at least two Availability Zones
AZ1=$(aws ec2 describe-availability-zones --query 'AvailabilityZones[0].ZoneName' --output text)
AZ2=$(aws ec2 describe-availability-zones --query 'AvailabilityZones[1].ZoneName' --output text)

SUBNET1=$(aws ec2 create-subnet --vpc-id $VPC_ID --cidr-block 10.42.1.0/24 --availability-zone $AZ1 \
  --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=$LAB-public-a}]" \
  --query Subnet.SubnetId --output text)
SUBNET2=$(aws ec2 create-subnet --vpc-id $VPC_ID --cidr-block 10.42.2.0/24 --availability-zone $AZ2 \
  --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=$LAB-public-b}]" \
  --query Subnet.SubnetId --output text)
aws ec2 associate-route-table --route-table-id $RT_ID --subnet-id $SUBNET1 --query AssociationId --output text
aws ec2 associate-route-table --route-table-id $RT_ID --subnet-id $SUBNET2 --query AssociationId --output text

aws rds create-db-subnet-group --db-subnet-group-name $LAB-subnets \
  --db-subnet-group-description "budget alert lab" \
  --subnet-ids $SUBNET1 $SUBNET2 --query DBSubnetGroup.SubnetGroupStatus --output text
```

**✅ Network check:** confirm the network before creating the database.

```bash
echo "VPC=$VPC_ID IGW=$IGW_ID RT=$RT_ID SUBNETS=$SUBNET1,$SUBNET2"
aws ec2 describe-route-tables --route-table-ids $RT_ID \
  --query 'RouteTables[0].Routes[?DestinationCidrBlock==`0.0.0.0/0`].GatewayId' --output text
aws ec2 describe-vpc-attribute --vpc-id $VPC_ID --attribute enableDnsHostnames \
  --query 'EnableDnsHostnames.Value' --output text
```

Check four things:
- All six IDs are set (none says `None`).
- The route prints your `igw-…` ID.
- DNS hostnames prints `True`. If it prints `False`, re-run the `modify-vpc-attribute` line. Without DNS hostnames, RDS can't give the instance a public endpoint.
- `create-db-subnet-group` printed `Complete`.

> These IDs live only in your current shell. If you open a new terminal, re-export them. Look them up with `aws ec2 describe-vpcs --filters Name=tag:Name,Values=$LAB-vpc` and the equivalent calls for the other resources.

#### 15b. The security group and the RDS instance

```bash
SG_ID=$(aws ec2 create-security-group --group-name $LAB-rds \
  --description "budget alert lab RDS" --vpc-id $VPC_ID --query GroupId --output text)
aws ec2 authorize-security-group-ingress --group-id $SG_ID --protocol tcp --port 5432 --cidr $MY_IP

PG_VERSION=$(aws rds describe-db-engine-versions --engine postgres \
  --db-parameter-group-family postgres16 --query 'DBEngineVersions[-1].EngineVersion' --output text)

aws rds create-db-instance \
  --db-instance-identifier $DB_ID \
  --engine postgres --engine-version $PG_VERSION \
  --db-instance-class db.t4g.micro --allocated-storage 20 \
  --master-username postgres --master-user-password "$DB_PASSWORD" \
  --db-name litellm \
  --db-parameter-group-name $LAB-pg16 \
  --db-subnet-group-name $LAB-subnets \
  --vpc-security-group-ids $SG_ID \
  --publicly-accessible --no-multi-az --backup-retention-period 0

aws rds wait db-instance-available --db-instance-identifier $DB_ID   # ~5–10 min
```

Point `psql` at it:

```bash
export PGHOST=$(aws rds describe-db-instances --db-instance-identifier $DB_ID \
  --query 'DBInstances[0].Endpoint.Address' --output text)
export PGPORT=5432 PGUSER=postgres PGPASSWORD="$DB_PASSWORD" PGDATABASE=litellm PGSSLMODE=require

psql -c "SHOW shared_preload_libraries;"
```

**✅ Checkpoint 8:** the output includes `pg_cron`. If it doesn't, run `aws rds reboot-db-instance --db-instance-identifier $DB_ID`, wait for the instance, and check again.

### Step 16: Deploy the Lambda and the RDS → Lambda permission

```bash
(cd lambda && npm ci && npm test)          # produces lambda/build/src

cat > infra/terraform.tfvars <<EOF
region                 = "$AWS_REGION"
name                   = "budget-alert-mailer"
db_instance_identifier = "$DB_ID"
cc_emails              = ["lead@example.com"]
EOF

terraform -chdir=infra init
terraform -chdir=infra apply                # review the plan, then type yes
export LAMBDA_ARN=$(terraform -chdir=infra output -raw lambda_arn)
```

What Terraform created (see `infra/main.tf`):

| Resource | Purpose |
|---|---|
| `aws_lambda_function.mailer` | The log-only mailer |
| `aws_lambda_function_event_invoke_config` + `aws_sqs_queue.dlq` | 2 async retries, then the DLQ |
| `aws_iam_role.rds_invoke` | Assumed by RDS. Allows `lambda:InvokeFunction` on the mailer only |
| `aws_db_instance_role_association.lambda` | Attaches that role to your instance with feature `Lambda` |
| CloudWatch alarms | Lambda `Errors` > 0, and DLQ depth > 0 |

**✅ Checkpoint 9:**

```bash
aws rds describe-db-instances --db-instance-identifier $DB_ID \
  --query 'DBInstances[0].AssociatedRoles' --output table
```

The table shows the `budget-alert-mailer-rds-invoke` role with `FeatureName = Lambda` and `Status = ACTIVE`.

### Step 17: Prove that RDS can invoke Lambda

Start a log tail in a **second terminal** and leave it running:

```bash
aws logs tail /aws/lambda/budget-alert-mailer --follow --format short
```

Back in the first terminal:

```bash
psql -c "CREATE EXTENSION IF NOT EXISTS aws_lambda CASCADE;"

psql -c "SELECT status_code FROM aws_lambda.invoke(
  aws_commons.create_lambda_function_arn('$LAMBDA_ARN'),
  '{\"outbox_id\":0,\"key_alias\":\"smoke-test\",\"user_email\":\"you@example.com\",\"threshold_pct\":50,\"spend\":5,\"max_budget\":10,\"period_key\":\"none\"}'::json,
  'Event');"
```

**✅ Checkpoint 10:** `status_code` is `202`, and within a few seconds the log tail shows a line like this:

```
... INFO {"msg":"budget alert (log-only, no email sent)","outboxId":0,"thresholdPct":50,"to":["you@example.com"],"cc":["lead@example.com"],"subject":"smoke-test has used 50% of its budget",...}
```

If it fails, see [Troubleshooting](#troubleshooting).

### Step 18: Install the alerting objects

The lab database has no LiteLLM yet, so create the stub tables first. With a real LiteLLM pointed at this database, skip this step, because LiteLLM's migrations create the tables.

```bash
psql -f test/sql/litellm_stub.sql

LITELLM_DB=litellm ./scripts/apply-sql.sh
```

`apply-sql.sh` runs these files in order:
- `000` and `001` (extension, outbox, trigger) and `002` (dispatcher, with your `LAMBDA_ARN`) in the `litellm` database
- `003` in the `postgres` database, which is where pg_cron lives by default (`cron.database_name`). It schedules `budget_alerts.dispatch()` every 30 seconds **in** the `litellm` database.

**✅ Checkpoint 11:**

```bash
psql -d postgres -c "SELECT jobname, schedule, database, active FROM cron.job;"
```

```
           jobname           |  schedule  | database | active
-----------------------------+------------+----------+--------
 budget-alert-dispatch       | 30 seconds | litellm  | t
 budget-alert-outbox-cleanup | 17 3 * * * | litellm  | t
```

### Step 19: Trigger a real alert

```bash
psql <<'SQL'
INSERT INTO "LiteLLM_UserTable" VALUES ('alice', 'alice@example.com');
INSERT INTO "LiteLLM_VerificationToken" (token, key_alias, user_id, max_budget, budget_duration, budget_reset_at)
VALUES ('hash-alice', 'alice-dev', 'alice', 100, '30d', now() + interval '30 days');

UPDATE "LiteLLM_VerificationToken" SET spend = 55 WHERE key_alias = 'alice-dev';
SELECT id, key_alias, threshold_pct, spend, dispatched_at FROM budget_alerts.outbox;
SQL
```

The row starts with an empty `dispatched_at`. Within about 30 seconds:

- the log tail prints `"subject":"alice-dev has used 50% of its budget"`
- running `psql -c "SELECT id, threshold_pct, dispatched_at, attempts, last_error FROM budget_alerts.outbox;"` shows `dispatched_at` set

Now walk through the other two thresholds, waiting about 30 s after each so you can watch it arrive:

```bash
psql -c "UPDATE \"LiteLLM_VerificationToken\" SET spend = 76 WHERE key_alias = 'alice-dev';"   # → "75% of its budget"
psql -c "UPDATE \"LiteLLM_VerificationToken\" SET spend = 91 WHERE key_alias = 'alice-dev';"   # → "90% of its budget"
```

Finally, check the jump behavior on AWS. A new key goes from 0 to 95% in one write, and **three** log lines should appear, for 50%, 75% and 90%:

```bash
psql -c "INSERT INTO \"LiteLLM_VerificationToken\" (token, key_alias, user_id, max_budget) VALUES ('hash-jump', 'jump-dev', 'alice', 10);" \
     -c "UPDATE \"LiteLLM_VerificationToken\" SET spend = 9.5 WHERE key_alias = 'jump-dev';"
```

**✅ Checkpoint 12:** you've completed the full flow on AWS: spend write → trigger → outbox → pg_cron → `aws_lambda.invoke` → Lambda log.

Inspect the scheduler too:

```bash
psql -d postgres -c "SELECT status, return_message, start_time FROM cron.job_run_details ORDER BY start_time DESC LIMIT 5;"
```

### Step 20 (optional): Use a real LiteLLM proxy

Point a LiteLLM proxy at this database (`DATABASE_URL=postgresql://postgres:<pw>@$PGHOST:5432/litellm`). Use a fresh database or drop the stub tables first, so that LiteLLM's migrations create the real schema. Then re-run `./scripts/apply-sql.sh`.

Next, create a user with an email and a key with a tiny budget:

```bash
curl -X POST "$LITELLM_URL/user/new" -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  -H "Content-Type: application/json" -d '{"user_id":"alice","user_email":"alice@example.com"}'
curl -X POST "$LITELLM_URL/key/generate" -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  -H "Content-Type: application/json" -d '{"user_id":"alice","key_alias":"alice-dev","max_budget":0.02}'
```

Send requests with that key until `/key/info` shows spend ≥ $0.01. About 10 s later (LiteLLM's batch write) plus up to 30 s (pg_cron), the alert appears in the logs.

### Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `VPC_ID` is `None` / `Invalid id: "None"` | No default VPC (common in Control Tower accounts) | Build the lab VPC in Step 15a |
| `zsh: no matches found: ResourceType=…` | Unquoted `--tag-specifications` | Wrap the value in double quotes, as in Step 15a |
| `DBSubnetGroupDoesNotCoverEnoughAZs` | Subnet group needs two AZs | Create both subnets in Step 15a |
| `create-db-instance` fails with a DNS or public-access error, or the endpoint doesn't resolve | VPC DNS hostnames is off | `aws ec2 modify-vpc-attribute --vpc-id $VPC_ID --enable-dns-hostnames`, then the network check |
| `psql` times out connecting to RDS (`timeout expired`) | The security group allows a different IP than the one your port-5432 traffic uses. This is common on corporate networks, where HTTPS and other ports leave through different public IPs. Also possible: no internet route, or your IP changed | Compare `curl -4 -s https://checkip.amazonaws.com` with the `portquiz.net:5432` command in Step 13. Allow the port-5432 IP: `aws ec2 authorize-security-group-ingress --group-id $SG_ID --protocol tcp --port 5432 --cidr <ip>/32`. Then run the network check in Step 15a |
| `MY_IP` is just `/32` | `portquiz.net` unreachable, or the page format changed | Ask your network team for the egress IP used for TCP 5432, or temporarily use `curl -4 -s https://checkip.amazonaws.com` and check that `psql` connects |
| `invoke` hangs or `could not connect` | No route from RDS to Lambda | The lab uses a public instance with default SG egress. For a private instance: add a NAT gateway, or a Lambda VPC endpoint plus `rds.custom_dns_resolution=1` and a reboot |
| `AccessDeniedException` / `not authorized to perform: lambda:InvokeFunction` | Role not associated, or wrong ARN | Checkpoint 9. `LAMBDA_ARN` must match the function in the role policy |
| `function aws_lambda.invoke … does not exist` | Extension not installed in **this** database | `CREATE EXTENSION aws_lambda CASCADE;` in `litellm` |
| `pg_cron can only be loaded via shared_preload_libraries` | Parameter not applied | Checkpoint 8. Reboot the instance |
| `can only create extension in database postgres` | pg_cron must live in `cron.database_name` | Run `003` with `-d postgres` (as `apply-sql.sh` does) |
| Outbox row with `attempts` rising and a `last_error` | Dispatch failing | Read `last_error`. Fix it and the row is retried automatically |
| No outbox row after the UPDATE | Not a crossing, already alerted this period, or `max_budget` is NULL | Recheck the trigger condition in Step 3 |
| Thresholds still `{50}` after re-running `001` | Existing settings rows are never overwritten | `UPDATE budget_alerts.settings SET thresholds = '{50,75,90}';` |
| Lambda log shows `"no recipient"` | Key's user has no email and `cc_emails` is empty | Set `user_email` or `cc_emails` |

### Clean up Part 2

```bash
terraform -chdir=infra destroy                      # Lambda, roles, DLQ, alarms, role association
./scripts/destroy-lab.sh                            # everything from Steps 14–15
```

`destroy-lab.sh` finds the hand-made resources by name and tag (using `LAB`, `DB_ID`, `AWS_PROFILE`, and `AWS_REGION`), so it works from a new terminal where the IDs are no longer set. It lists what it found, asks for confirmation, and skips anything already gone. The equivalent manual commands are:

```bash
aws rds delete-db-instance --db-instance-identifier $DB_ID --skip-final-snapshot
aws rds wait db-instance-deleted --db-instance-identifier $DB_ID
aws rds delete-db-parameter-group --db-parameter-group-name $LAB-pg16
aws rds delete-db-subnet-group --db-subnet-group-name $LAB-subnets

# RDS can take a few minutes to release its network interfaces after deletion.
# If the next commands report DependencyViolation, wait a minute and retry.
aws ec2 delete-security-group --group-id $SG_ID
aws ec2 delete-subnet --subnet-id $SUBNET1
aws ec2 delete-subnet --subnet-id $SUBNET2
aws ec2 delete-route-table --route-table-id $RT_ID
aws ec2 detach-internet-gateway --internet-gateway-id $IGW_ID --vpc-id $VPC_ID
aws ec2 delete-internet-gateway --internet-gateway-id $IGW_ID
aws ec2 delete-vpc --vpc-id $VPC_ID
rm infra/terraform.tfvars
```

---

## Part 3: Next step, send real email with SES

When you're ready to replace the console log:

1. Verify a sending domain in SES (with DKIM) and request production access.
2. In `lambda/src/alert.ts`, replace the `log(...)` call with an SES v2 `SendEmailCommand`:

   ```ts
   await ses.send(new SendEmailCommand({
     FromEmailAddress: process.env.SENDER_EMAIL,
     Destination: { ToAddresses: to, CcAddresses: cc },
     Content: { Simple: { Subject: { Data: subject }, Body: { Text: { Data: text } } } },
   }));
   ```

   Let errors propagate, so Lambda retries and then dead-letters the event.
3. Add `SENDER_EMAIL` to the Lambda's environment, and add this to its policy in `infra/main.tf`:

   ```hcl
   {
     Effect    = "Allow"
     Action    = "ses:SendEmail"
     Resource  = "arn:aws:ses:<region>:<account>:identity/<your-domain>"
     Condition = { StringEquals = { "ses:FromAddress" = "<sender>" } }
   }
   ```

Nothing on the database side changes.

---

## What you learned

- How to detect a **threshold crossing** inside PostgreSQL with a row trigger, without slowing down or risking the application's writes.
- The **transactional outbox** pattern, with dedup by a `UNIQUE` constraint instead of a cache.
- Handling **multiple thresholds**: one alert per threshold per period, including when a single write crosses several.
- How RDS calls AWS: the `aws_lambda` extension, an IAM role associated with feature `Lambda`, and a network path.
- How to schedule in-database work with **pg_cron**, and how to make it safe to overlap with `FOR UPDATE SKIP LOCKED`.
- How Lambda **async invocation** handles retries and dead-lettering.
