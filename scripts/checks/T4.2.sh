#!/usr/bin/env bash
# Purpose: Loads `.env`, rebuilds/starts all 6 services, verifies unauth `401`,
#          `400` validation on invalid settings payloads, `PUT {"interval_seconds":30}`
#          updating poller cadence to ~30s within ~2m without restart, then resets `60`.
# Risks:   Medium. Temporarily doubles check frequency (`interval_seconds=30`) for
#          ~2 minutes and resets `interval_seconds` to `60` on exit (overwriting
#          any custom interval). Uses 1 attempt from the `5/min` login rate limit.
set -euo pipefail

if [[ -f .env ]]; then set -a; source .env; set +a; fi
ADMIN_PW="${ADMIN_PASSWORD:-admin}"

cleanup() {
  docker compose exec -T db psql -U uptime -d uptime -c "UPDATE settings SET value='60' WHERE key='interval_seconds';" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker compose up -d --build db server1 server2 server3 poller dashboard-api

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

unauth_code="$(curl -s -o /dev/null -w '%{http_code}' http://localhost:8080/api/admin/settings)"
if [[ "$unauth_code" != "401" ]]; then
  echo "FAIL: GET /api/admin/settings without token returned $unauth_code (expected 401)" >&2
  exit 1
fi

login_body="$(curl -sf -X POST http://localhost:8080/api/admin/login \
  -H 'Content-Type: application/json' \
  -d "{\"password\":\"${ADMIN_PW}\"}")"
token="$(node -e 'console.log(JSON.parse(process.argv[1]).token)' "$login_body")"

get_json="$(curl -sf http://localhost:8080/api/admin/settings -H "Authorization: Bearer ${token}")"
echo "Initial GET /api/admin/settings: $get_json"
node -e '
  const d = JSON.parse(process.argv[1]);
  for (const k of ["interval_seconds", "timeout_ms", "retention_days", "failure_threshold"]) {
    if (!Number.isInteger(d[k]) || d[k] < 1) throw new Error("Missing or invalid key: " + k);
  }
' "$get_json"

for bad_payload in '{"interval_seconds":0}' '{"bogus":1}' '{"interval_seconds":1.5}' '{"interval_seconds":"30"}' '{}'; do
  code="$(curl -s -o /dev/null -w '%{http_code}' -X PUT http://localhost:8080/api/admin/settings \
    -H "Authorization: Bearer ${token}" \
    -H 'Content-Type: application/json' \
    -d "$bad_payload")"
  echo "Validation test ${bad_payload} -> HTTP ${code}"
  if [[ "$code" != "400" ]]; then
    echo "FAIL: expected 400 for ${bad_payload}, got ${code}" >&2
    exit 1
  fi
done

update_ts="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT now();")"
put_resp="$(curl -sf -X PUT http://localhost:8080/api/admin/settings \
  -H "Authorization: Bearer ${token}" \
  -H 'Content-Type: application/json' \
  -d '{"interval_seconds":30}')"
echo "PUT interval_seconds=30 -> $put_resp"

node -e '
  const d = JSON.parse(process.argv[1]);
  if (d.ok !== true || d.interval_seconds !== 30) throw new Error("Unexpected PUT response: " + process.argv[1]);
' "$put_resp"

db_val="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT value FROM settings WHERE key='interval_seconds';")"
if [[ "$db_val" != "30" ]]; then
  echo "FAIL: expected DB interval_seconds=30, got $db_val" >&2
  exit 1
fi

echo "Waiting up to 130s for new check rows at ~30s cadence without restarting poller..."
for i in $(seq 1 44); do
  cycles="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(DISTINCT checked_at) FROM checks WHERE checked_at > '${update_ts}';")"
  if [[ "$cycles" -ge 3 ]]; then
    break
  fi
  sleep 3
done

docker compose exec -T db psql -U uptime -d uptime -c "SELECT DISTINCT checked_at FROM checks WHERE checked_at > '${update_ts}' ORDER BY checked_at DESC LIMIT 4;"

gap_sec="$(docker compose exec -T db psql -U uptime -d uptime -tAc "
  WITH c AS (
    SELECT DISTINCT checked_at
    FROM checks
    WHERE checked_at > '${update_ts}'
    ORDER BY checked_at DESC
    LIMIT 2
  )
  SELECT round(EXTRACT(EPOCH FROM (max(checked_at) - min(checked_at))))::int FROM c;
")"
echo "Measured interval between last 2 cycles: ${gap_sec}s"
if [[ -z "$gap_sec" || "$gap_sec" -lt 25 || "$gap_sec" -gt 35 ]]; then
  echo "FAIL: expected ~30s cadence after PUT interval_seconds=30, got ${gap_sec}s" >&2
  exit 1
fi

curl -sf -X PUT http://localhost:8080/api/admin/settings \
  -H "Authorization: Bearer ${token}" \
  -H 'Content-Type: application/json' \
  -d '{"interval_seconds":60}' >/dev/null
echo "Reset interval_seconds back to 60"

echo "PASS: T4.2 admin settings endpoints verified"
