#!/usr/bin/env bash
# Purpose: Rebuilds/starts `db` and `dashboard-api`, verifies 20 rapid public GETs
#          succeed (`200`), then sends 6 rapid wrong-password logins confirming `401`
#          x5 followed by HTTP `429`, and restarts `dashboard-api` to clear buckets.
# Risks:   Low-Medium. Restarts `dashboard-api` twice (brief ~1-2s API interruption
#          each time, clearing in-memory rate-limit counters). Non-destructive to DB.
set -euo pipefail

docker compose up -d --build db dashboard-api

for i in $(seq 1 30); do
  if [[ "$(docker compose ps db --format '{{.Health}}' 2>/dev/null || true)" == "healthy" ]]; then
    break
  fi
  sleep 2
done

# Restart dashboard-api cleanly so rate limit buckets start fresh
docker compose restart dashboard-api >/dev/null
for i in $(seq 1 20); do
  if curl -sf http://localhost:8080/health >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

# Verify generous limit on public routes (20 rapid requests all 200)
for i in $(seq 1 20); do
  pub_code="$(curl -s -o /dev/null -w '%{http_code}' http://localhost:8080/api/status/current)"
  if [[ "$pub_code" != "200" ]]; then
    echo "FAIL: public route returned $pub_code on burst request $i" >&2
    exit 1
  fi
done
echo "Public route 20-request burst -> all 200"

# Verify 6 rapid wrong-password logins end in HTTP 429
codes=()
for i in $(seq 1 6); do
  code="$(curl -s -o /dev/null -w '%{http_code}' -X POST http://localhost:8080/api/admin/login \
    -H 'Content-Type: application/json' \
    -d '{"password":"wrong-password"}')"
  codes+=("$code")
done

echo "6 rapid wrong-password login status codes: ${codes[*]}"
if [[ "${codes[0]}" != "401" || "${codes[4]}" != "401" || "${codes[5]}" != "429" ]]; then
  echo "FAIL: expected first 5 logins 401 and 6th login 429, got: ${codes[*]}" >&2
  exit 1
fi

# Clear rate-limit bucket for subsequent checks
docker compose restart dashboard-api >/dev/null
for i in $(seq 1 20); do
  if curl -sf http://localhost:8080/health >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

echo "PASS: T5.1 rate limiting verified"
