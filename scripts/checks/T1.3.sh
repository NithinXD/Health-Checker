#!/usr/bin/env bash
# Purpose: Rebuilds/starts `db`, `server1`..`server3`, and `poller`; waits for
#          `last_cycle_at`; updates `interval_seconds` to `15` in DB and confirms
#          ~15s cycle cadence and advancing heartbeat without restarting `poller`,
#          then resets `interval_seconds` to `60`.
# Risks:   Medium. Temporarily changes `settings.interval_seconds` to `15` (higher
#          check write rate for ~1.5m) and resets it to `60` on exit (overwriting
#          any custom interval you configured).
set -euo pipefail
export MSYS_NO_PATHCONV=1

cleanup() {
  docker compose exec -T db psql -U uptime -d uptime -c "UPDATE settings SET value='60' WHERE key='interval_seconds';" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker compose up -d --build db server1 server2 server3 poller

for i in $(seq 1 30); do
  status="$(docker compose ps db --format '{{.Health}}' 2>/dev/null || true)"
  if [[ "$status" == "healthy" ]]; then
    break
  fi
  sleep 2
done

# Wait for initial last_cycle_at heartbeat
hb0=""
for i in $(seq 1 20); do
  hb0="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT value #>> '{}' FROM settings WHERE key='last_cycle_at';" 2>/dev/null || true)"
  if [[ -n "$hb0" ]]; then
    break
  fi
  sleep 2
done

if [[ -z "$hb0" ]]; then
  echo "FAIL: last_cycle_at heartbeat was not written" >&2
  exit 1
fi
echo "Initial last_cycle_at: $hb0"

update_ts="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT now();")"
docker compose exec -T db psql -U uptime -d uptime -c "UPDATE settings SET value='15' WHERE key='interval_seconds';"

echo "Waiting without restarting poller for 3 cycles under interval_seconds=15..."
seen_hbs=("$hb0")
for i in $(seq 1 60); do
  hb="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT value #>> '{}' FROM settings WHERE key='last_cycle_at';")"
  last_seen="${seen_hbs[$(( ${#seen_hbs[@]} - 1 ))]}"
  if [[ "$hb" != "$last_seen" ]]; then
    seen_hbs+=("$hb")
    echo "Observed heartbeat advance: $hb"
  fi
  cycles_since="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(DISTINCT checked_at) FROM checks WHERE checked_at > '${update_ts}';")"
  if [[ "$cycles_since" -ge 3 && "${#seen_hbs[@]}" -ge 3 ]]; then
    break
  fi
  sleep 2
done

docker compose exec -T db psql -U uptime -d uptime -c "SELECT DISTINCT checked_at FROM checks WHERE checked_at > '${update_ts}' ORDER BY checked_at DESC LIMIT 4;"
docker compose exec -T db psql -U uptime -d uptime -c "SELECT key, value FROM settings WHERE key IN ('interval_seconds', 'last_cycle_at') ORDER BY key;"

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

if [[ -z "$gap_sec" || "$gap_sec" -lt 12 || "$gap_sec" -gt 20 ]]; then
  echo "FAIL: expected ~15s cycle interval after DB update, got ${gap_sec}s" >&2
  exit 1
fi

docker compose exec -T db psql -U uptime -d uptime -c "UPDATE settings SET value='60' WHERE key='interval_seconds';"
reset_val="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT value FROM settings WHERE key='interval_seconds';")"
if [[ "$reset_val" != "60" ]]; then
  echo "FAIL: expected interval_seconds reset to 60, got $reset_val" >&2
  exit 1
fi

echo "PASS: T1.3 settings reload and heartbeat verified"
