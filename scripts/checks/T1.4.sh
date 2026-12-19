#!/usr/bin/env bash
# Purpose: Rebuilds/starts `db`, `server1`..`server3`, and `poller`; inserts
#          synthetic 200-day-old and 89-day-old rows on `target_id=1`; restarts
#          `poller` to trigger startup retention cleanup; verifies the 200-day row
#          is purged while the 89-day row and recent checks remain, then cleans up.
# Risks:   Medium. Restarts `poller`, which executes real retention deletion
#          against `checks` (any real rows older than `retention_days` will be
#          permanently purged). Assumes `target_id=1` exists; leaves the synthetic
#          `retention_keep_test` row behind if aborted before line 52.
set -euo pipefail
export MSYS_NO_PATHCONV=1

docker compose up -d --build db server1 server2 server3 poller

for i in $(seq 1 30); do
  status="$(docker compose ps db --format '{{.Health}}' 2>/dev/null || true)"
  if [[ "$status" == "healthy" ]]; then
    break
  fi
  sleep 2
done

# Ensure at least one recent cycle exists
for i in $(seq 1 15); do
  recent_cnt="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM checks WHERE checked_at >= now() - INTERVAL '5 minutes';")"
  if [[ "$recent_cnt" -ge 3 ]]; then
    break
  fi
  sleep 2
done

# Insert one row older than retention (200 days ago) and one inside retention (89 days ago)
docker compose exec -T db psql -U uptime -d uptime -c "
  INSERT INTO checks (target_id, checked_at, ok, http_status, latency_ms, error)
  VALUES
    (1, now() - INTERVAL '200 days', true, 200, 5, null),
    (1, now() - INTERVAL '89 days', true, 200, 5, 'retention_keep_test');
"

before_recent="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM checks WHERE checked_at >= now() - INTERVAL '5 minutes';")"
echo "Recent rows before restart: $before_recent"

echo "Restarting poller to trigger startup retention cleanup..."
restart_svcs=(poller)
if docker compose ps --services --filter status=running | grep -qx "poller-standby"; then
  restart_svcs+=(poller-standby)
fi
docker compose restart "${restart_svcs[@]}"

# Wait for startup cycle + retention cleanup to run
for i in $(seq 1 20); do
  old_cnt="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM checks WHERE checked_at < now() - INTERVAL '150 days';")"
  if [[ "$old_cnt" == "0" ]]; then
    break
  fi
  sleep 2
done

old_cnt="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM checks WHERE checked_at < now() - INTERVAL '150 days';")"
keep_89="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM checks WHERE error = 'retention_keep_test';")"
after_recent="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM checks WHERE checked_at >= now() - INTERVAL '5 minutes';")"

# Remove the synthetic 89-day test row
docker compose exec -T db psql -U uptime -d uptime -c "DELETE FROM checks WHERE error = 'retention_keep_test';" >/dev/null

echo "200-day rows remaining: $old_cnt"
echo "89-day test row remaining: $keep_89"
echo "Recent rows remaining: $after_recent"
docker compose logs poller --tail 10

if [[ "$old_cnt" != "0" ]]; then
  echo "FAIL: expected 200-day-old check row to be deleted" >&2
  exit 1
fi
if [[ "$keep_89" != "1" ]]; then
  echo "FAIL: expected 89-day-old check row inside 90-day window to remain" >&2
  exit 1
fi
if [[ "$after_recent" -lt "$before_recent" ]]; then
  echo "FAIL: recent check rows were unexpectedly deleted" >&2
  exit 1
fi

echo "PASS: T1.4 retention cleanup verified"
