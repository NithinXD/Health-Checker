#!/usr/bin/env bash
set -euo pipefail
export MSYS_NO_PATHCONV=1

cleanup() {
  docker compose exec -T db psql -U uptime -d uptime -c "DELETE FROM checks WHERE error = 't2_3_cap_test';" >/dev/null 2>&1 || true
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

# Wait until at least one check exists today
for i in $(seq 1 20); do
  cnt="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM checks WHERE date(checked_at AT TIME ZONE 'UTC') = (now() AT TIME ZONE 'UTC')::date;")"
  if [[ "$cnt" -ge 3 ]]; then
    break
  fi
  sleep 3
done

today_utc="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT to_char((now() AT TIME ZONE 'UTC')::date, 'YYYY-MM-DD');")"
daily_json="$(curl -sf http://localhost:8080/api/status/daily)"
echo "Today UTC: $today_utc"
echo "Daily response (default): $daily_json"

for id in 1 2 3; do
  name="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT name FROM targets WHERE id=${id};")"
  db_counts="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*), count(*) FILTER (WHERE NOT ok) FROM checks WHERE target_id=${id} AND date(checked_at AT TIME ZONE 'UTC')=(now() AT TIME ZONE 'UTC')::date;")"
  db_total="${db_counts%%|*}"
  db_failed="${db_counts##*|}"
  echo "DB check target=${name} (${id}): total=${db_total} failed=${db_failed}"

  node -e '
    const d = JSON.parse(process.argv[1]);
    const name = process.argv[2];
    const day = process.argv[3];
    const dbTotal = Number(process.argv[4]);
    const dbFailed = Number(process.argv[5]);
    if (d.days !== 30) throw new Error("expected default days=30, got " + d.days);
    const row = d.rows.find(r => r.name === name && r.day === day);
    if (!row) throw new Error("missing today row for " + name);
    if (row.total !== dbTotal || row.failed !== dbFailed) {
      throw new Error(`mismatch for ${name}: api=${JSON.stringify(row)} db=${dbTotal}/${dbFailed}`);
    }
  ' "$daily_json" "$name" "$today_utc" "$db_total" "$db_failed"
done

# Verify days=9999 is capped at 365 (both metadata and SQL window)
docker compose exec -T db psql -U uptime -d uptime -c "
  INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error)
  VALUES
    (1, ((now() AT TIME ZONE 'UTC')::date - INTERVAL '364 days') AT TIME ZONE 'UTC' + INTERVAL '1 hour', true, 200, 10, 't2_3_cap_test'),
    (1, ((now() AT TIME ZONE 'UTC')::date - INTERVAL '366 days') AT TIME ZONE 'UTC' + INTERVAL '1 hour', true, 200, 10, 't2_3_cap_test');
" >/dev/null

day_364="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT to_char(((now() AT TIME ZONE 'UTC')::date - INTERVAL '364 days')::date, 'YYYY-MM-DD');")"
day_366="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT to_char(((now() AT TIME ZONE 'UTC')::date - INTERVAL '366 days')::date, 'YYYY-MM-DD');")"
capped_json="$(curl -sf 'http://localhost:8080/api/status/daily?days=9999')"

node -e '
  const d = JSON.parse(process.argv[1]);
  const day364 = process.argv[2];
  const day366 = process.argv[3];
  if (d.days !== 365) throw new Error("expected capped days=365, got " + d.days);
  if (!d.rows.some(r => r.name === "server1" && r.day === day364)) {
    throw new Error("expected 364-day-old row to be included: " + day364);
  }
  if (d.rows.some(r => r.name === "server1" && r.day === day366)) {
    throw new Error("expected 366-day-old row to be excluded (cap at 365): " + day366);
  }
  console.log("Cap at 365 verified:", { days: d.days, included: day364, excluded: day366 });
' "$capped_json" "$day_364" "$day_366"

echo "PASS: T2.3 /api/status/daily verified"
