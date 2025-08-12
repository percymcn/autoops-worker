#!/usr/bin/env bash
set -euo pipefail
: "${API:?Set API (hub base URL, e.g. http://192.168.1.242:45788)}"
: "${KEY:?Set KEY (x-api-key)}"
: "${CF_API_TOKEN:?}"
: "${DOMAINS:?}"

DEFAULT_API_KEY="${DEFAULT_API_KEY:-changeme}"
VECTOR_ID="${VECTOR_ID:-}"
TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"
SLACK_WEBHOOK_URL="${SLACK_WEBHOOK_URL:-}"
RUN_SERVICES="${RUN_SERVICES:-1}"
DRY_RUN="${DRY_RUN:-0}"
BRANCH="${BRANCH:-agent-go-all-in}"

JOB_ID="go-all-in-$(date +%s)"

payload=$(cat <<JSON
{
  "id":"$JOB_ID",
  "repo":"https://github.com/percymcn/autoops-worker.git",
  "branch":"$BRANCH",
  "size":"big",
  "deploy":"bash go_all_in_AGENT.sh",
  "env":{
    "CF_API_TOKEN":"$CF_API_TOKEN",
    "DOMAINS":"$DOMAINS",
    "DEFAULT_API_KEY":"$DEFAULT_API_KEY",
    "VECTOR_ID":"$VECTOR_ID",
    "TELEGRAM_BOT_TOKEN":"$TELEGRAM_BOT_TOKEN",
    "TELEGRAM_CHAT_ID":"$TELEGRAM_CHAT_ID",
    "SLACK_WEBHOOK_URL":"$SLACK_WEBHOOK_URL",
    "RUN_SERVICES":"$RUN_SERVICES",
    "DRY_RUN":"$DRY_RUN"
  }
}
JSON
)

curl -fsSL -H "x-api-key: $KEY" -H "Content-Type: application/json" -d "$payload" "$API/submit"
echo
