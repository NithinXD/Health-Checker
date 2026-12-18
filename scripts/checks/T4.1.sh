#!/usr/bin/env bash
# Purpose: Loads `.env`, rebuilds/starts `db` and `dashboard-api`, and verifies
#          wrong password -> `401`, missing/invalid Bearer JWT -> `401`, valid
#          login issues an 8h JWT, and guarded `/api/admin/session` returns `200`.
# Risks:   Low-Medium. Uses 1 failed + 1 valid login against `POST /api/admin/login`
#          (counts toward the `5 req/min` rate limit; may return `429` if other
#          login tests ran within the last 60s). Non-destructive to DB data.
set -euo pipefail

if [[ -f .env ]]; then set -a; source .env; set +a; fi

docker compose up -d --build db dashboard-api

for i in $(seq 1 30); do
  if [[ "$(docker compose ps db --format '{{.Health}}' 2>/dev/null || true)" == "healthy" ]]; then
    break
  fi
  sleep 2
done

for i in $(seq 1 20); do
  if curl -sf http://localhost:8080/health >/dev/null 2>&1; then
    break
  fi
  sleep 1
done

ADMIN_PW="${ADMIN_PASSWORD:-admin}"

bad_code="$(curl -s -o /dev/null -w '%{http_code}' -X POST http://localhost:8080/api/admin/login \
  -H 'Content-Type: application/json' \
  -d '{"password":"wrong-password"}')"
echo "Wrong password login status: $bad_code"
if [[ "$bad_code" != "401" ]]; then
  echo "FAIL: expected 401 for wrong password, got $bad_code" >&2
  exit 1
fi

unauth_code="$(curl -s -o /dev/null -w '%{http_code}' http://localhost:8080/api/admin/session)"
echo "Guarded route without token status: $unauth_code"
if [[ "$unauth_code" != "401" ]]; then
  echo "FAIL: expected 401 without token, got $unauth_code" >&2
  exit 1
fi

bad_tok_code="$(curl -s -o /dev/null -w '%{http_code}' http://localhost:8080/api/admin/session \
  -H 'Authorization: Bearer invalid.token.here')"
echo "Guarded route with invalid token status: $bad_tok_code"
if [[ "$bad_tok_code" != "401" ]]; then
  echo "FAIL: expected 401 with invalid token, got $bad_tok_code" >&2
  exit 1
fi

login_body="$(curl -sf -X POST http://localhost:8080/api/admin/login \
  -H 'Content-Type: application/json' \
  -d "{\"password\":\"${ADMIN_PW}\"}")"

token="$(node -e '
  const d = JSON.parse(process.argv[1]);
  if (!d.token || typeof d.token !== "string") throw new Error("Missing token");
  const payload = JSON.parse(Buffer.from(d.token.split(".")[1], "base64url").toString());
  if (payload.exp - payload.iat !== 8 * 3600) {
    throw new Error("Expected 8h token expiry, got " + (payload.exp - payload.iat));
  }
  console.log(d.token);
' "$login_body")"
echo "Valid login obtained 8h JWT token"

auth_code="$(curl -s -o /dev/null -w '%{http_code}' http://localhost:8080/api/admin/session \
  -H "Authorization: Bearer ${token}")"
echo "Guarded route with valid token status: $auth_code"
if [[ "$auth_code" != "200" ]]; then
  echo "FAIL: expected 200 with valid token, got $auth_code" >&2
  exit 1
fi

echo "PASS: T4.1 admin login and auth guard verified"
