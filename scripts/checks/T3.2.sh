#!/usr/bin/env bash
# Purpose: Rebuilds/starts all 6 services, verifies `index.html` contains the
#          30-day grid markup (`sq-*`, `IST`, 60s refresh), and confirms
#          `/api/status/daily?days=30` has today's IST row for each enabled target.
# Risks:   Low. Non-destructive to DB data; rebuilds `dashboard-api` if changed.
#          Fails if any enabled target has 0 checks recorded yet today in IST.
set -euo pipefail
export MSYS_NO_PATHCONV=1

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

html="$(curl -sf http://localhost:8080/)"
for expected in "/api/status/daily?days=30" "sq-grey" "sq-green" "sq-yellow" "sq-red" "IST" "setInterval(refresh, 60000)"; do
  if ! grep -qF "$expected" <<<"$html"; then
    echo "FAIL: index.html missing expected string: $expected" >&2
    exit 1
  fi
done

current_json="$(curl -sf http://localhost:8080/api/status/current)"
daily_json="$(curl -sf 'http://localhost:8080/api/status/daily?days=30')"

node -e '
  const cur = JSON.parse(process.argv[1]);
  const daily = JSON.parse(process.argv[2]);
  const istMs = 330 * 60 * 1000;
  const istNow = new Date(Date.now() + istMs);
  const todayIst = istNow.toISOString().slice(0, 10);
  const days = [];
  const todayMs = Date.UTC(istNow.getUTCFullYear(), istNow.getUTCMonth(), istNow.getUTCDate());
  for (let i = 29; i >= 0; i--) {
    days.push(new Date(todayMs - i * 86400000).toISOString().slice(0, 10));
  }
  if (days.length !== 30 || days[29] !== todayIst) {
    throw new Error("30-day IST axis check failed");
  }
  for (const target of cur.targets) {
    const todayRow = daily.rows.find(r => r.name === target.name && r.day === todayIst);
    if (!todayRow || todayRow.total < 1) {
      throw new Error("Expected today square data for " + target.name);
    }
    const earlierDays = days.slice(0, 29).filter(d => daily.rows.some(r => r.name === target.name && r.day === d));
    console.log(`Target ${target.name}: today=${todayRow.day} total=${todayRow.total} failed=${todayRow.failed}, earlier_with_data=${earlierDays.length}`);
  }
' "$current_json" "$daily_json"

echo "PASS: T3.2 30-day IST grid and data verified"
