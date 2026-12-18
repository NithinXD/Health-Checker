#!/usr/bin/env bash
set -euo pipefail

docker compose down -v
docker compose up -d db

for i in $(seq 1 30); do
  status="$(docker compose ps db --format '{{.Health}}' 2>/dev/null || true)"
  if [[ "$status" == "healthy" ]]; then
    break
  fi
  sleep 2
done

status="$(docker compose ps db --format '{{.Health}}' 2>/dev/null || true)"
if [[ "$status" != "healthy" ]]; then
  echo "FAIL: db is not healthy ($status)" >&2
  exit 1
fi

tables="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT table_name FROM information_schema.tables WHERE table_schema='public' ORDER BY table_name;")"
echo "Tables:"
echo "$tables"

for tbl in checks settings targets; do
  if ! grep -qx "$tbl" <<<"$tables"; then
    echo "FAIL: missing table $tbl" >&2
    exit 1
  fi
done

target_count="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM targets;")"
echo "targets count: $target_count"
if [[ "$target_count" != "3" ]]; then
  echo "FAIL: expected 3 targets, got $target_count" >&2
  exit 1
fi

settings_keys="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT key FROM settings ORDER BY key;")"
echo "settings keys:"
echo "$settings_keys"

expected_keys=$'failure_threshold\ninterval_seconds\nretention_days\ntimeout_ms'
if [[ "$settings_keys" != "$expected_keys" ]]; then
  echo "FAIL: unexpected settings keys" >&2
  exit 1
fi

echo "PASS: T0.2 schema and seed verified"
