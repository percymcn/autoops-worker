#!/usr/bin/env bash
set -euo pipefail
: "${API:?Set API (hub base URL, e.g. https://hub.domain/api)}"
: "${KEY:?Set KEY (x-api-key)}"

# minimal env (add/remove as needed)
CF_API_TOKEN="${CF_API_TOKEN:?}"
DOMAINS="${DOMAINS:?}"
DEFAULT_API_KEY="${DEFAULT_API_KEY:-changeme}"
VECTOR_ID="${VECTOR_ID:-}"
TELEGRAM_BOT_TOKEN="${TELEGRAM_BOT_TOKEN:-}"
TELEGRAM_CHAT_ID="${TELEGRAM_CHAT_ID:-}"
SLACK_WEBHOOK_URL="${SLACK_WEBHOOK_URL:-}"
RUN_SERVICES="${RUN_SERVICES:-1}"
DRY_RUN="${DRY_RUN:-0}"

tmp="$(mktemp)"
cat > "$tmp" <<JSON
{
  "id":"go-all-in",
  "repo":"https://github.com/percymcn/autoops-worker.git",
  "branch":"main",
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

curl -fsSL -H "x-api-key: $KEY" -H "Content-Type: application/json" -d @"$tmp" "$API/submit"
echo
rm -f "$tmp"
