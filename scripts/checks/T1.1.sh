#!/usr/bin/env bash
# Purpose: Rebuilds/starts `db`, `server1`..`server3`, and `poller` from a clean
#          volume and waits up to ~130s to confirm >= 2 `ok=true` check rows
#          with non-null `latency_ms` are written per seeded target.
# Risks:   HIGH (DESTRUCTIVE). Runs `docker compose down -v`, wiping all data in
#          `pgdata` and stopping `dashboard-api` without restarting it. Takes
#          ~1-2 minutes and fails if any target is unhealthy during startup.
set -euo pipefail
export MSYS_NO_PATHCONV=1

docker compose down -v
docker compose up -d --build db server1 server2 server3 poller

for i in $(seq 1 30); do
  status="$(docker compose ps db --format '{{.Health}}' 2>/dev/null || true)"
  if [[ "$status" == "healthy" ]]; then
    break
  fi
  sleep 2
done

echo "Waiting up to 130s for 2 poller cycles (~60s interval)..."
for i in $(seq 1 26); do
  counts="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM (SELECT target_id FROM checks GROUP BY target_id HAVING count(*) >= 2) t;" 2>/dev/null || echo "0")"
  if [[ "$counts" == "3" ]]; then
    break
  fi
  sleep 5
done

docker compose exec -T db psql -U uptime -d uptime -c "SELECT target_id, count(*), bool_and(ok) AS all_ok, count(latency_ms) AS non_null_latency FROM checks GROUP BY 1 ORDER BY 1;"

bad="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM checks WHERE ok IS DISTINCT FROM true OR latency_ms IS NULL;")"
ready_targets="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM (SELECT target_id FROM checks GROUP BY target_id HAVING count(*) >= 2) t;")"

if [[ "$ready_targets" != "3" ]]; then
  docker compose logs poller --tail 30
  echo "FAIL: expected 3 targets with >= 2 rows, got $ready_targets" >&2
  exit 1
fi

if [[ "$bad" != "0" ]]; then
  echo "FAIL: found $bad rows with ok!=true or null latency_ms" >&2
  exit 1
fi

echo "PASS: T1.1 poller check cycles verified"
