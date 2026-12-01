#!/usr/bin/env bash
# Sends N requests with a virtual key to the lab's fake model (≈ $0.028 each),
# then prints the key's spend. Usage: scripts/spend.sh <sk-key> [N] [delay-seconds]
set -euo pipefail

KEY="${1:?usage: spend.sh <sk-key> [N] [delay]}"
N="${2:-1}"
DELAY="${3:-1}"
URL="${LITELLM_URL:-http://localhost:4000}"

for _ in $(seq 1 "$N"); do
  code=$(curl -s -o /dev/null -w '%{http_code}' "$URL/v1/chat/completions" \
    -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
    -d '{"model":"fake-gpt","messages":[{"role":"user","content":"hi"}]}')
  printf '%s ' "$code"   # 200 = served; 4xx with "Budget has been exceeded" = blocked
  sleep "$DELAY"
done
echo

curl -s "$URL/key/info" -H "Authorization: Bearer $KEY" |
  python3 -c 'import sys, json; i = json.load(sys.stdin)["info"]; print("spend=%.3f max_budget=%s" % (i["spend"], i["max_budget"]))'
