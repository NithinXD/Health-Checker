#!/usr/bin/env bash
# Purpose: Loads `.env`, rebuilds/starts all 6 services, checks unauth `401` and
#          invalid URL `400` validation, creates `t4_3_temp`, waits for a poll row,
#          sets `enabled=false` to verify checks stop, then deletes the temp target.
# Risks:   Low-Medium. Temporarily creates a target and check rows (removed by
#          `DELETE` / `EXIT` trap). Assumes `target_id=1` is enabled to detect the
#          post-disable cycle; uses 1 attempt from the `5/min` login rate limit.
set -euo pipefail

if [[ -f .env ]]; then set -a; source .env; set +a; fi
ADMIN_PW="${ADMIN_PASSWORD:-admin}"
TEST_TARGET_ID=""

cleanup() {
  if [[ -n "$TEST_TARGET_ID" ]]; then
    docker compose exec -T db psql -U uptime -d uptime -c "DELETE FROM targets WHERE id = ${TEST_TARGET_ID};" >/dev/null 2>&1 || true
  fi
  docker compose exec -T db psql -U uptime -d uptime -c "DELETE FROM targets WHERE name LIKE 't4_3_temp%';" >/dev/null 2>&1 || true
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

unauth_code="$(curl -s -o /dev/null -w '%{http_code}' http://localhost:8080/api/admin/targets)"
if [[ "$unauth_code" != "401" ]]; then
  echo "FAIL: GET /api/admin/targets without token returned $unauth_code" >&2
  exit 1
fi

login_body="$(curl -sf -X POST http://localhost:8080/api/admin/login \
  -H 'Content-Type: application/json' \
  -d "{\"password\":\"${ADMIN_PW}\"}")"
token="$(node -e 'console.log(JSON.parse(process.argv[1]).token)' "$login_body")"

for bad_url in 'ftp://server1:3000/health' 'not-a-url' 'javascript:alert(1)'; do
  code="$(curl -s -o /dev/null -w '%{http_code}' -X POST http://localhost:8080/api/admin/targets \
    -H "Authorization: Bearer ${token}" \
    -H 'Content-Type: application/json' \
    -d "{\"name\":\"t4_3_bad\",\"health_url\":\"${bad_url}\"}")"
  if [[ "$code" != "400" ]]; then
    echo "FAIL: expected 400 for invalid URL ${bad_url}, got ${code}" >&2
    exit 1
  fi
done
echo "Invalid URL validation (400) verified"

create_ts="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT now();")"
created="$(curl -sf -X POST http://localhost:8080/api/admin/targets \
  -H "Authorization: Bearer ${token}" \
  -H 'Content-Type: application/json' \
  -d '{"name":"t4_3_temp","health_url":"http://server1:3000/health"}')"
echo "Created target: $created"

TEST_TARGET_ID="$(node -e '
  const t = JSON.parse(process.argv[1]);
  if (!Number.isInteger(t.id) || t.name !== "t4_3_temp" || t.enabled !== true) {
    throw new Error("Unexpected create response");
  }
  console.log(t.id);
' "$created")"

echo "Waiting up to 75s for poller check row on new target id=${TEST_TARGET_ID}..."
new_rows="0"
for i in $(seq 1 25); do
  new_rows="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM checks WHERE target_id=${TEST_TARGET_ID} AND checked_at > '${create_ts}';")"
  if [[ "$new_rows" -ge 1 ]]; then
    break
  fi
  sleep 3
done

if [[ "$new_rows" -lt 1 ]]; then
  echo "FAIL: no check rows appeared for new target within one interval" >&2
  exit 1
fi
echo "Check row appeared for t4_3_temp (count=${new_rows})"

disabled_resp="$(curl -sf -X PUT "http://localhost:8080/api/admin/targets/${TEST_TARGET_ID}" \
  -H "Authorization: Bearer ${token}" \
  -H 'Content-Type: application/json' \
  -d '{"enabled":false}')"
echo "Disabled target: $disabled_resp"

disable_ts="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT now();")"
echo "Waiting up to 75s for next cycle to verify disabled target receives 0 new rows..."
for i in $(seq 1 25); do
  other_cycles="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(DISTINCT checked_at) FROM checks WHERE target_id=1 AND checked_at > '${disable_ts}';")"
  if [[ "$other_cycles" -ge 1 ]]; then
    break
  fi
  sleep 3
done

after_disable_rows="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM checks WHERE target_id=${TEST_TARGET_ID} AND checked_at > '${disable_ts}';")"
if [[ "$after_disable_rows" != "0" ]]; then
  echo "FAIL: expected 0 new check rows for disabled target, got $after_disable_rows" >&2
  exit 1
fi
echo "Confirmed disabled target stopped receiving checks"

curl -sf -X DELETE "http://localhost:8080/api/admin/targets/${TEST_TARGET_ID}" \
  -H "Authorization: Bearer ${token}" >/dev/null
TEST_TARGET_ID=""

cur_json="$(curl -sf http://localhost:8080/api/status/current)"
list_json="$(curl -sf http://localhost:8080/api/admin/targets -H "Authorization: Bearer ${token}")"
node -e '
  const cur = JSON.parse(process.argv[1]);
  const list = JSON.parse(process.argv[2]);
  if (cur.targets.some(t => t.name === "t4_3_temp")) {
    throw new Error("Deleted target still in /api/status/current");
  }
  if (list.targets.some(t => t.name === "t4_3_temp")) {
    throw new Error("Deleted target still in /api/admin/targets");
  }
' "$cur_json" "$list_json"
echo "Confirmed deleted target disappeared from /api/status/current and /api/admin/targets"

echo "PASS: T4.3 admin targets CRUD verified"
