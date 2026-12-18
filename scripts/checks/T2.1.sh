#!/usr/bin/env bash
set -euo pipefail
export MSYS_NO_PATHCONV=1

docker compose up -d --build db dashboard-api

for i in $(seq 1 30); do
  if [[ "$(docker compose ps db --format '{{.Health}}' 2>/dev/null || true)" == "healthy" ]]; then
    break
  fi
  sleep 2
done

body=""
for i in $(seq 1 20); do
  if out="$(curl -sf http://localhost:8080/health 2>/dev/null)"; then
    body="$out"
    break
  fi
  sleep 1
done

echo "GET /health -> $body"
if [[ "$body" != '{"status":"ok"}' ]]; then
  docker compose logs dashboard-api --tail 30
  echo "FAIL: expected {\"status\":\"ok\"}, got: $body" >&2
  exit 1
fi

echo "PASS: T2.1 dashboard-api /health verified"
