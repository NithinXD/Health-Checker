#!/usr/bin/env bash
# Purpose: Rebuilds/starts all 6 services; checks `/api/status/current` baseline,
#          verifies an unchecked temp target returns `ok: null`, stops `server2`
#          for up to 2m until `ok: false`, and starts `server2` to confirm `ok: true`.
# Risks:   Medium. Stops `server2` for up to 2m (recording real `ok=false` rows in
#          `checks`), temporarily inserts/deletes `t2_2_empty_target`, and expects
#          exactly 3 enabled `ok: true` targets on baseline (extra or down custom
#          targets cause the baseline loop to wait ~100s before continuing).
set -euo pipefail
export MSYS_NO_PATHCONV=1

cleanup() {
  docker compose exec -T db psql -U uptime -d uptime -c "DELETE FROM targets WHERE name = 't2_2_empty_target';" >/dev/null 2>&1 || true
  docker start server2 >/dev/null 2>&1 || true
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

# Ensure at least one check cycle has completed and all 3 are ok
echo "Waiting for healthy /api/status/current baseline..."
for i in $(seq 1 20); do
  json="$(curl -sf http://localhost:8080/api/status/current)"
  if node -e '
    const d = JSON.parse(process.argv[1]);
    if (!d.poller_last_cycle) process.exit(1);
    if (!Array.isArray(d.targets) || d.targets.length !== 3) process.exit(1);
    if (!d.targets.every(t => t.ok === true && t.checked_at && typeof t.latency_ms === "number")) process.exit(1);
  ' "$json" 2>/dev/null; then
    echo "Baseline /api/status/current: $json"
    break
  fi
  sleep 5
done

# Test target with no checks yet returns ok: null
docker compose exec -T db psql -U uptime -d uptime -c "INSERT INTO targets (name, health_url) VALUES ('t2_2_empty_target', 'http://server1:3000/health');" >/dev/null
json_with_null="$(curl -sf http://localhost:8080/api/status/current)"
node -e '
  const d = JSON.parse(process.argv[1]);
  const empty = d.targets.find(t => t.name === "t2_2_empty_target");
  if (!empty || empty.ok !== null || empty.checked_at !== null || empty.latency_ms !== null) {
    console.error("Expected ok:null for unchecked target, got:", empty);
    process.exit(1);
  }
' "$json_with_null"
docker compose exec -T db psql -U uptime -d uptime -c "DELETE FROM targets WHERE name = 't2_2_empty_target';" >/dev/null
echo "Unchecked target ok:null verified"

echo "Stopping server2 and waiting up to 2 minutes for ok:false..."
docker stop server2

flipped=0
for i in $(seq 1 26); do
  json="$(curl -sf http://localhost:8080/api/status/current)"
  if node -e '
    const d = JSON.parse(process.argv[1]);
    const byName = Object.fromEntries(d.targets.map(t => [t.name, t]));
    if (byName.server2?.ok === false && byName.server1?.ok === true && byName.server3?.ok === true) {
      console.log("Down state:", JSON.stringify(d));
      process.exit(0);
    }
    process.exit(1);
  ' "$json" 2>/dev/null; then
    flipped=1
    break
  fi
  sleep 5
done

if [[ "$flipped" != "1" ]]; then
  echo "FAIL: server2 did not flip to ok:false within 2 minutes" >&2
  exit 1
fi

echo "Starting server2 and waiting for recovery..."
docker start server2
recovered=0
for i in $(seq 1 20); do
  json="$(curl -sf http://localhost:8080/api/status/current)"
  if node -e '
    const d = JSON.parse(process.argv[1]);
    if (d.targets.every(t => t.ok === true)) {
      console.log("Recovered state:", JSON.stringify(d));
      process.exit(0);
    }
    process.exit(1);
  ' "$json" 2>/dev/null; then
    recovered=1
    break
  fi
  sleep 5
done

if [[ "$recovered" != "1" ]]; then
  echo "FAIL: server2 did not recover to ok:true" >&2
  exit 1
fi

echo "PASS: T2.2 /api/status/current verified"
