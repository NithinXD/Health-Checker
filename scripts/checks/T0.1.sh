#!/usr/bin/env bash
# Purpose: Verifies the Section 4 project skeleton files/directories exist and
#          starts Postgres (`db`) via Compose, waiting up to 60s for healthy status.
# Risks:   Low. Leaves the `db` container running using the existing `pgdata`
#          volume (non-destructive). Fails if `.env` is missing required secrets
#          used by `docker-compose.yml`.
set -euo pipefail

required_files=(
  "docker-compose.yml"
  "db/init.sql"
  "api/Dockerfile"
  "api/package.json"
  "api/server.js"
  "api/web/index.html"
  "api/web/admin.html"
  "poller/Dockerfile"
  "poller/package.json"
  "poller/poller.js"
  "scripts/checks"
  "README.md"
)

for path in "${required_files[@]}"; do
  if [[ ! -e "$path" ]]; then
    echo "FAIL: missing required path: $path" >&2
    exit 1
  fi
done

docker compose up -d db

for i in $(seq 1 30); do
  status="$(docker compose ps db --format '{{.Health}}' 2>/dev/null || true)"
  if [[ "$status" == "healthy" ]]; then
    docker compose ps
    echo "PASS: T0.1 db is healthy"
    exit 0
  fi
  sleep 2
done

docker compose ps
docker compose logs db --tail 30
echo "FAIL: T0.1 db did not become healthy" >&2
exit 1
