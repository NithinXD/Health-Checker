#!/usr/bin/env bash
# Purpose: Rebuilds/starts all 6 services, checks `index.html` contains stale
#          banner logic (`> 3m`), stops `poller` for 3-4m until `poller_last_cycle`
#          exceeds 3 minutes old, then starts `poller` and verifies recovery.
# Risks:   Medium. Stops `poller` for 3-4 minutes, leaving a real gap in check
#          collection (no rows written during that time) and displaying the stale
#          warning banner on the live dashboard. `EXIT` trap restarts `poller`.
set -euo pipefail
export MSYS_NO_PATHCONV=1

standby_was_running=0

cleanup() {
  docker start poller >/dev/null 2>&1 || true
  if [[ "$standby_was_running" == "1" ]]; then
    docker start poller-standby >/dev/null 2>&1 || true
  fi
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

html="$(curl -sf http://localhost:8080/)"
for expected in "stale-warning" "STALE_THRESHOLD_MS = 3 * 60 * 1000" "updateStaleBanner"; do
  if ! grep -qF "$expected" <<<"$html"; then
    echo "FAIL: index.html missing expected stale warning code: $expected" >&2
    exit 1
  fi
done

# Ensure fresh heartbeat before stopping poller
for i in $(seq 1 15); do
  cur="$(curl -sf http://localhost:8080/api/status/current)"
  if node -e '
    const d = JSON.parse(process.argv[1]);
    if (!d.poller_last_cycle) process.exit(1);
    const age = Date.now() - Date.parse(d.poller_last_cycle);
    if (age > 180000) process.exit(1);
    console.log("Fresh heartbeat before stop:", d.poller_last_cycle, "age_ms=" + age);
  ' "$cur" 2>/dev/null; then
    break
  fi
  sleep 3
done

echo "Stopping poller and waiting 3-4 minutes until poller_last_cycle > 3 minutes old..."
if docker compose ps --services --filter status=running | grep -qx "poller-standby"; then
  standby_was_running=1
  docker stop poller poller-standby
else
  docker stop poller
fi

stale=0
for i in $(seq 1 48); do
  cur="$(curl -sf http://localhost:8080/api/status/current)"
  if node -e '
    const d = JSON.parse(process.argv[1]);
    const age = Date.now() - Date.parse(d.poller_last_cycle);
    if (age > 180000) {
      console.log("Stale heartbeat detected:", d.poller_last_cycle, "age_ms=" + age);
      process.exit(0);
    }
    process.exit(1);
  ' "$cur" 2>/dev/null; then
    stale=1
    break
  fi
  sleep 5
done

if [[ "$stale" != "1" ]]; then
  echo "FAIL: poller_last_cycle did not exceed 3 minutes after stopping poller" >&2
  exit 1
fi

echo "Starting poller and waiting for warning to clear..."
if [[ "$standby_was_running" == "1" ]]; then
  docker start poller poller-standby
else
  docker start poller
fi

cleared=0
for i in $(seq 1 20); do
  cur="$(curl -sf http://localhost:8080/api/status/current)"
  if node -e '
    const d = JSON.parse(process.argv[1]);
    const age = Date.now() - Date.parse(d.poller_last_cycle);
    if (age <= 180000) {
      console.log("Fresh heartbeat restored:", d.poller_last_cycle, "age_ms=" + age);
      process.exit(0);
    }
    process.exit(1);
  ' "$cur" 2>/dev/null; then
    cleared=1
    break
  fi
  sleep 3
done

if [[ "$cleared" != "1" ]]; then
  echo "FAIL: poller_last_cycle did not refresh after starting poller" >&2
  exit 1
fi

echo "PASS: T3.3 stale poller warning verified"
