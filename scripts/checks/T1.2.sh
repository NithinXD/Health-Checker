#!/usr/bin/env bash
# Purpose: Rebuilds/starts `db`, `server1`..`server3`, and `poller`; unit-tests
#          `checkOne()` error paths (`HTTP 503`, `TimeoutError`, `ECONNREFUSED`);
#          stops `server2` for ~2m to confirm `ok=false` rows; restarts `server2`
#          and confirms recovery to `ok=true`.
# Risks:   Medium. Stops `server2` for ~2 minutes (writing real `ok=false` rows
#          into `checks` and adding downtime to today's stats). If aborted with
#          Ctrl+C before line 77, `server2` remains stopped (`docker start server2`).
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

echo "1) Verifying error paths (non-200, timeout, connection refused) inside poller..."
docker compose exec -T poller node --input-type=module <<'EOF'
import http from 'node:http';
import assert from 'node:assert/strict';
import { checkOne } from './poller.js';

const srv = http.createServer((req, res) => {
  if (req.url === '/err503') { res.writeHead(503); res.end('fail'); return; }
  if (req.url === '/slow') { setTimeout(() => { res.writeHead(200); res.end('late'); }, 500); return; }
  res.writeHead(200); res.end('ok');
});
await new Promise((r) => srv.listen(0, '127.0.0.1', r));
const { port } = srv.address();

const r200 = await checkOne({ id: 1, health_url: `http://127.0.0.1:${port}/health` }, 1000);
assert.equal(r200.ok, true);
assert.equal(r200.httpStatus, 200);
assert.equal(r200.error, null);

const r503 = await checkOne({ id: 1, health_url: `http://127.0.0.1:${port}/err503` }, 1000);
assert.equal(r503.ok, false);
assert.equal(r503.httpStatus, 503);
assert.equal(r503.error, 'HTTP 503');

const rTimeout = await checkOne({ id: 1, health_url: `http://127.0.0.1:${port}/slow` }, 100);
assert.equal(rTimeout.ok, false);
assert.equal(rTimeout.httpStatus, null);
assert.equal(rTimeout.error, 'TimeoutError');

await new Promise((r) => srv.close(r));
const rRefused = await checkOne({ id: 1, health_url: `http://127.0.0.1:${port}/health` }, 1000);
assert.equal(rRefused.ok, false);
assert.equal(rRefused.httpStatus, null);
assert.equal(rRefused.error, 'ECONNREFUSED');

console.log('Unit error paths verified:', { r503: r503.error, rTimeout: rTimeout.error, rRefused: rRefused.error });
EOF

echo "2) Stopping server2 and waiting for 2 poll cycles (~2 minutes)..."
docker stop server2
stop_ts="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT now();")"

for i in $(seq 1 30); do
  cycles="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(DISTINCT checked_at) FROM checks WHERE checked_at > '${stop_ts}';")"
  if [[ "$cycles" -ge 2 ]]; then
    break
  fi
  sleep 5
done

docker compose exec -T db psql -U uptime -d uptime -c "SELECT t.name, c.ok, c.error FROM checks c JOIN targets t ON t.id=c.target_id ORDER BY c.checked_at DESC, t.name ASC LIMIT 6;"

s2_fail="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM (SELECT t.name, c.ok, c.error FROM checks c JOIN targets t ON t.id=c.target_id ORDER BY c.checked_at DESC LIMIT 6) sub WHERE name='server2' AND ok=false AND error IS NOT NULL;")"
s13_ok="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM (SELECT t.name, c.ok FROM checks c JOIN targets t ON t.id=c.target_id ORDER BY c.checked_at DESC LIMIT 6) sub WHERE name IN ('server1','server3') AND ok=true;")"

if [[ "$s2_fail" -ne 2 || "$s13_ok" -ne 4 ]]; then
  echo "FAIL: expected 2 server2 failures and 4 server1/server3 ok rows (got s2_fail=$s2_fail s13_ok=$s13_ok)" >&2
  docker start server2 || true
  exit 1
fi

echo "3) Starting server2 and waiting for recovery check..."
docker start server2
start_ts="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT now();")"

recovered="0"
for i in $(seq 1 20); do
  recovered="$(docker compose exec -T db psql -U uptime -d uptime -tAc "SELECT count(*) FROM checks c JOIN targets t ON t.id=c.target_id WHERE t.name='server2' AND c.checked_at > '${start_ts}' AND c.ok=true;")"
  if [[ "$recovered" -ge 1 ]]; then
    break
  fi
  sleep 5
done

docker compose exec -T db psql -U uptime -d uptime -c "SELECT t.name, c.ok, c.http_status, c.error FROM checks c JOIN targets t ON t.id=c.target_id WHERE c.checked_at > '${start_ts}' ORDER BY c.checked_at DESC, t.name ASC LIMIT 3;"

if [[ "$recovered" -lt 1 ]]; then
  echo "FAIL: server2 did not return to ok=true after start" >&2
  exit 1
fi

echo "PASS: T1.2 poller failure recording and recovery verified"
