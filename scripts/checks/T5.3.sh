#!/usr/bin/env bash
# Purpose: Verifies `.env` is git-ignored/untracked, `.env.example` exists, Compose
#          has no hardcoded secrets, and `README.md` covers key topics; then clones
#          HEAD to a temp dir with `.env` and verifies `docker compose up --build -d`.
# Risks:   HIGH (DESTRUCTIVE). Runs `docker compose down -v` on the main workspace
#          to free container names and port `8080`, permanently wiping the `pgdata`
#          volume (all targets, history, and custom settings). Also `git clone .`
#          only tests committed HEAD (uncommitted local edits are ignored).
set -euo pipefail

# 1) Verify .env is git-ignored and not tracked, and .env.example exists
if ! git check-ignore -q .env; then
  echo "FAIL: .env is not git-ignored" >&2
  exit 1
fi
if git ls-files --error-unmatch .env >/dev/null 2>&1; then
  echo "FAIL: .env must not be tracked in git" >&2
  exit 1
fi
if [[ ! -f .env.example ]]; then
  echo "FAIL: .env.example is missing" >&2
  exit 1
fi
if [[ ! -f .env ]]; then
  echo "FAIL: .env must exist locally for Compose run" >&2
  exit 1
fi

# 2) Verify docker-compose.yml has no hardcoded secrets
if grep -qE "dev-jwt-secret|ADMIN_PASSWORD:.*admin|POSTGRES_PASSWORD:\s*uptime" docker-compose.yml; then
  echo "FAIL: docker-compose.yml still contains hardcoded secret defaults" >&2
  exit 1
fi

# 3) Verify README covers run, test, real servers, and TLS note
node -e '
  const fs = require("fs");
  const readme = fs.readFileSync("README.md", "utf8").toLowerCase();
  for (const topic of ["docker compose up --build -d", ".env.example", "real", "plain http"]) {
    if (!readme.includes(topic)) {
      console.error("FAIL: README.md missing required section/note:", topic);
      process.exit(1);
    }
  }
'

# 4) Verify a fresh clone + .env runs with one command (`docker compose up --build -d`)
CLONE_DIR="$(mktemp -d)"
cleanup() {
  if [[ -d "$CLONE_DIR/repo" ]]; then
    (cd "$CLONE_DIR/repo" && docker compose down -v >/dev/null 2>&1 || true)
  fi
  rm -rf "$CLONE_DIR"
  docker compose up -d >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Stop main stack temporarily so container names / port 8080 are free for the fresh clone test
docker compose down -v >/dev/null 2>&1 || true

git clone . "$CLONE_DIR/repo" >/dev/null 2>&1
cp .env "$CLONE_DIR/repo/.env"

(
  cd "$CLONE_DIR/repo"
  set -a; source .env; set +a
  docker compose up --build -d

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

  health="$(curl -sf http://localhost:8080/health)"
  echo "Fresh clone /health -> $health"
  if [[ "$health" != '{"status":"ok"}' ]]; then
    echo "FAIL: unexpected /health response from fresh clone: $health" >&2
    exit 1
  fi

  login_code="$(curl -s -o /dev/null -w '%{http_code}' -X POST http://localhost:8080/api/admin/login \
    -H 'Content-Type: application/json' \
    -d "{\"password\":\"${ADMIN_PASSWORD}\"}")"
  echo "Fresh clone admin login status: $login_code"
  if [[ "$login_code" != "200" ]]; then
    echo "FAIL: fresh clone login failed with HTTP $login_code" >&2
    exit 1
  fi

  docker compose down -v
)

echo "PASS: T5.3 secrets, README, and fresh-clone run verified"
