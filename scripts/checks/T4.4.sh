#!/usr/bin/env bash
# Purpose: Loads `.env`, rebuilds/starts all 6 services, verifies `admin.html`
#          DOM/forms/dialog/`Disable` wording and absence of web storage usage,
#          and tests interval update + target add/disable/delete against `/api/status/*`.
# Risks:   Medium. Temporarily mutates `interval_seconds` to `30` and resets it
#          to `60` on exit (overwriting custom intervals), adds/deletes temp target
#          `t4_4_ui_test`, and uses 1 attempt from the `5/min` login rate limit.
set -euo pipefail

if [[ -f .env ]]; then set -a; source .env; set +a; fi
ADMIN_PW="${ADMIN_PASSWORD:-admin}"
TEMP_TARGET_ID=""

cleanup() {
  if [[ -n "$TEMP_TARGET_ID" ]]; then
    docker compose exec -T db psql -U uptime -d uptime -c "DELETE FROM targets WHERE id = ${TEMP_TARGET_ID};" >/dev/null 2>&1 || true
  fi
  docker compose exec -T db psql -U uptime -d uptime -c "DELETE FROM targets WHERE name LIKE 't4_4_ui_%';" >/dev/null 2>&1 || true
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

admin_html="$(curl -sf http://localhost:8080/admin.html)"
for expected in "login-form" "settings-form" "add-target-form" "targets-tbody" "delete-dialog" "Disable"; do
  if ! grep -qF "$expected" <<<"$admin_html"; then
    echo "FAIL: admin.html missing expected element/text: $expected" >&2
    exit 1
  fi
done

if grep -qE "localStorage|sessionStorage" <<<"$admin_html"; then
  echo "FAIL: admin.html must keep token in memory, not localStorage/sessionStorage" >&2
  exit 1
fi
echo "admin.html static checks passed (in-memory token, dialog, Disable wording)"

# Verify admin UI workflow against live backend + public dashboard reflection
login_body="$(curl -sf -X POST http://localhost:8080/api/admin/login \
  -H 'Content-Type: application/json' \
  -d "{\"password\":\"${ADMIN_PW}\"}")"
token="$(node -e 'console.log(JSON.parse(process.argv[1]).token)' "$login_body")"

curl -sf -X PUT http://localhost:8080/api/admin/settings \
  -H "Authorization: Bearer ${token}" \
  -H 'Content-Type: application/json' \
  -d '{"interval_seconds":30}' >/dev/null

created="$(curl -sf -X POST http://localhost:8080/api/admin/targets \
  -H "Authorization: Bearer ${token}" \
  -H 'Content-Type: application/json' \
  -d '{"name":"t4_4_ui_test","health_url":"http://server1:3000/health","enabled":true}')"
TEMP_TARGET_ID="$(node -e 'console.log(JSON.parse(process.argv[1]).id)' "$created")"

daily_json="$(curl -sf 'http://localhost:8080/api/status/daily?days=30')"
cur_json="$(curl -sf http://localhost:8080/api/status/current)"
node -e '
  const cur = JSON.parse(process.argv[1]);
  const daily = JSON.parse(process.argv[2]);
  if (daily.interval_seconds !== 30) throw new Error("Dashboard daily did not reflect interval_seconds=30");
  if (!cur.targets.some(t => t.name === "t4_4_ui_test")) throw new Error("Dashboard current missing added target");
' "$cur_json" "$daily_json"

curl -sf -X PUT "http://localhost:8080/api/admin/targets/${TEMP_TARGET_ID}" \
  -H "Authorization: Bearer ${token}" \
  -H 'Content-Type: application/json' \
  -d '{"enabled":false}' >/dev/null

cur_after_disable="$(curl -sf http://localhost:8080/api/status/current)"
node -e '
  const cur = JSON.parse(process.argv[1]);
  if (cur.targets.some(t => t.name === "t4_4_ui_test")) throw new Error("Disabled target still shown on dashboard");
' "$cur_after_disable"

curl -sf -X DELETE "http://localhost:8080/api/admin/targets/${TEMP_TARGET_ID}" \
  -H "Authorization: Bearer ${token}" >/dev/null
TEMP_TARGET_ID=""

curl -sf -X PUT http://localhost:8080/api/admin/settings \
  -H "Authorization: Bearer ${token}" \
  -H 'Content-Type: application/json' \
  -d '{"interval_seconds":60}' >/dev/null

echo "PASS: T4.4 admin page and dashboard reflection verified"
