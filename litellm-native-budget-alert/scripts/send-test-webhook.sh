#!/usr/bin/env bash
# POSTs a real LiteLLM webhook body (from lambda/test/fixtures/) to a URL,
# exactly as LiteLLM would: no auth header, Content-type: application/json.
# Usage: scripts/send-test-webhook.sh <url> [fixture-name]
#   fixture-name defaults to alice-soft-budget-crossed
# Optional env:
#   USER_EMAIL   replaces the fixture's user_email (the SES sandbox only
#                delivers to verified addresses)
#   TOKEN        replaces the hashed key token, so the dedup table sees a new key
set -euo pipefail

URL="${1:?usage: send-test-webhook.sh <url> [fixture-name]}"
NAME="${2:-alice-soft-budget-crossed}"
FIXTURE="$(cd "$(dirname "$0")/../lambda/test/fixtures" && pwd)/$NAME.json"

BODY=$(USER_EMAIL="${USER_EMAIL:-}" TOKEN="${TOKEN:-}" python3 -I -c '
import json, os, sys
e = json.load(open(sys.argv[1]))
if os.environ["USER_EMAIL"]: e["user_email"] = os.environ["USER_EMAIL"]
if os.environ["TOKEN"]: e["token"] = os.environ["TOKEN"]
print(json.dumps(e))' "$FIXTURE")

curl -s -w '\nHTTP %{http_code}\n' -X POST "$URL" \
  -H "Content-type: application/json" --data "$BODY"
