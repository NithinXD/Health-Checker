#!/usr/bin/env bash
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
for expected in "Uptime Monitor" "/api/status/current" "dot-green" "dot-red" "dot-grey"; do
  if ! grep -q "$expected" <<<"$html"; then
    echo "FAIL: / missing expected token: $expected" >&2
    exit 1
  fi
done

current_json="$(curl -sf http://localhost:8080/api/status/current)"
node -e '
  const d = JSON.parse(process.argv[1]);
  if (!Array.isArray(d.targets) || d.targets.length !== 3 || !d.targets.every(t => t.ok === true)) {
    throw new Error("Expected 3 ok:true targets, got " + process.argv[1]);
  }
  console.log("Live targets ready for green dots:", d.targets.map(t => `${t.name}:${t.ok}`).join(", "));
' "$current_json"

echo "PASS: T3.1 static index.html served at /"
