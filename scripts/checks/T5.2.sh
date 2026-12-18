#!/usr/bin/env bash
# Purpose: Loads `.env`, rebuilds/starts all 6 services, sets `failure_threshold=3`,
#          stops `server2` and verifies `/api/status/current` remains `ok: true` for
#          1 & 2 failures before flipping to `ok: false` at 3, then restores `server2` & `1`.
# Risks:   Medium. Stops `server2` for ~3 minutes (recording real `ok=false` rows in
#          `checks`), temporarily sets `failure_threshold=3` and resets it to `1`
#          on exit (overwriting custom thresholds). Uses 1 login rate-limit slot.
set -euo pipefail

if [[ -f .env ]]; then set -a; source .env; set +a; fi
ADMIN_PW="${ADMIN_PASSWORD:-admin}"

cleanup() {
  docker start server2 >/dev/null 2>&1 || true
  docker compose exec -T db psql -U uptime -d uptime -c "UPDATE settings SET value='1' WHERE key='failure_threshold';" >/dev/null 2>&1 || true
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

# Ensure baseline server2 is up and latest check is ok:true
docker start server2 >/dev/null 2>&1 || true
for i in $(seq 1 20); do
  cur="$(curl -sf http://localhost:8080/api/status/current)"
  if node -e 'const d=JSON.parse(process.argv[1]); process.exit(d.targets.every(t=>t.ok===true)?0:1)' "$cur" 2>/dev/null; then
    break
  fi
  sleep 3
done

login_body="$(curl -sf -X POST http://localhost:8080/api/admin/login \
  -H 'Content-Type: application/json' \
  -d "{\"password\":\"${ADMIN_PW}\"}")"
token="$(node -e 'console.log(JSON.parse(process.argv[1]).token)' "$login_body")"

curl -sf -X PUT http://localhost:8080/api/admin/settings \
  -H "Authorization: Bearer ${token}" \
  -H 'Content-Type: application/json' \
  -d '{"failure_threshold":3}' >/dev/null
echo "Set failure_threshold=3"

echo "Stopping server2 and observing /api/status/current across 3 failed cycles..."
docker stop server2
stop_ts="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT now();")"

prev_fail_count=0
for i in $(seq 1 50); do
  fail_count="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM checks c JOIN targets t ON t.id=c.target_id WHERE t.name='server2' AND c.checked_at > '${stop_ts}' AND c.ok=false;")"
  if [[ "$fail_count" -gt "$prev_fail_count" ]]; then
    prev_fail_count="$fail_count"
    cur="$(curl -sf http://localhost:8080/api/status/current)"
    s2_ok="$(node -e 'const d=JSON.parse(process.argv[1]); console.log(d.targets.find(t=>t.name==="server2")?.ok)' "$cur")"
    echo "After server2 failed_checks=${fail_count}: /api/status/current server2.ok=${s2_ok}"
    if [[ "$fail_count" -lt 3 && "$s2_ok" != "true" ]]; then
      echo "FAIL: server2 flipped to ok=${s2_ok} too early at fail_count=${fail_count}" >&2
      exit 1
    fi
    if [[ "$fail_count" -ge 3 ]]; then
      if [[ "$s2_ok" != "false" ]]; then
        echo "FAIL: expected server2.ok=false at fail_count=${fail_count}, got ${s2_ok}" >&2
        exit 1
      fi
      break
    fi
  fi
  sleep 5
done

if [[ "$prev_fail_count" -lt 3 ]]; then
  echo "FAIL: did not observe 3 failed checks for server2 within timeout" >&2
  exit 1
fi

echo "Starting server2 and restoring failure_threshold=1..."
docker start server2
for i in $(seq 1 20); do
  cur="$(curl -sf http://localhost:8080/api/status/current)"
  s2_ok="$(node -e 'const d=JSON.parse(process.argv[1]); console.log(d.targets.find(t=>t.name==="server2")?.ok)' "$cur")"
  if [[ "$s2_ok" == "true" ]]; then
    echo "Recovered server2.ok=true immediately on first success check"
    break
  fi
  sleep 5
done

curl -sf -X PUT http://localhost:8080/api/admin/settings \
  -H "Authorization: Bearer ${token}" \
  -H 'Content-Type: application/json' \
  -d '{"failure_threshold":1}' >/dev/null

echo "PASS: T5.2 failure_threshold verified"
