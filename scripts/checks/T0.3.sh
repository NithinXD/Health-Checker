#!/usr/bin/env bash
set -euo pipefail
export MSYS_NO_PATHCONV=1

docker compose up -d

for i in $(seq 1 30); do
  status="$(docker compose ps db --format '{{.Health}}' 2>/dev/null || true)"
  if [[ "$status" == "healthy" ]]; then
    break
  fi
  sleep 2
done

for srv in server1 server2 server3; do
  ok=""
  for i in $(seq 1 15); do
    if out="$(docker compose exec -T db sh -c "wget -qO- http://${srv}:3000/health" 2>/dev/null)"; then
      ok="$out"
      break
    fi
    sleep 1
  done
  echo "${srv}/health -> ${ok}"
  if [[ "$ok" != "ok" ]]; then
    echo "FAIL: ${srv}/health expected 'ok', got '${ok}'" >&2
    exit 1
  fi
done

status_404="$(docker compose exec -T db sh -c "wget -S -O /dev/null http://server1:3000/other 2>&1 || true")"
if ! grep -q "404" <<<"$status_404"; then
  echo "FAIL: expected 404 for /other, got: $status_404" >&2
  exit 1
fi
echo "server1/other -> 404 confirmed"

docker stop server2
if docker compose exec -T db sh -c "wget -qO- -T 2 http://server2:3000/health" >/dev/null 2>&1; then
  echo "FAIL: server2 should be unreachable after docker stop server2" >&2
  exit 1
fi
echo "server2 unreachable after stop confirmed"

docker start server2
ok2=""
for i in $(seq 1 15); do
  if out="$(docker compose exec -T db sh -c "wget -qO- http://server2:3000/health" 2>/dev/null)"; then
    ok2="$out"
    break
  fi
  sleep 1
done
if [[ "$ok2" != "ok" ]]; then
  echo "FAIL: server2 did not recover after docker start server2" >&2
  exit 1
fi
echo "server2 recovered -> ok"

echo "PASS: T0.3 dummy monitored servers verified"
