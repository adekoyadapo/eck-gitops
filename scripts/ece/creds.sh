#!/usr/bin/env bash
# shellcheck source=scripts/ece/lib.sh
source "$(dirname "$0")/lib.sh"

if [ ! -f "$ECE_GEN_DIR/elastic_password" ]; then
  die "Credentials file not found."
fi

if resolve_deployment; then
  info=$(curl_ece GET "/api/v1/deployments/$DEP_ID")
  es_endpoint=$(printf '%s' "$info" | python3 "$(dirname "$0")/ece_api.py" extract-endpoint)
  es_url="https://${es_endpoint}:9243"

  {
    echo "Deployment Name: $ECE_DEPLOYMENT_NAME"
    echo "Deployment URL: $es_url"
    echo "Username: elastic"
    echo "Credentials file: $ECE_GEN_DIR/elastic_password"
  } > "$ECE_GEN_DIR/access.txt"
  echo "Access metadata written to $ECE_GEN_DIR/access.txt"
fi
